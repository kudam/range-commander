import Foundation

enum RemoteProtocol: String, Codable, Sendable, CaseIterable {
    case ftp
    case ftps
    case smb
    case sftp

    var isEncrypted: Bool { self == .ftps || self == .smb || self == .sftp }

    var defaultPort: Int {
        switch self {
        case .ftp: 21
        case .ftps: 21
        case .smb: 445
        case .sftp: 22
        }
    }
}

struct RemoteLocation: Hashable, Sendable {
    let scheme: RemoteProtocol
    let host: String
    let port: Int
    let path: String

    init(scheme: RemoteProtocol, host: String, port: Int? = nil, path: String = "/") throws {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedHost.isEmpty,
              !normalizedHost.contains("/"),
              !normalizedHost.contains("@") else {
            throw FTPConnectionError.invalidLocation
        }

        let selectedPort = port ?? scheme.defaultPort
        guard (1...65535).contains(selectedPort) else {
            throw FTPConnectionError.invalidPort
        }

        self.scheme = scheme
        self.host = normalizedHost
        self.port = selectedPort
        self.path = try RemotePath.absolute(path)
    }

    func displayPath(_ path: String) -> String {
        let displayHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme.rawValue)://\(displayHost):\(port)\(path)"
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = scheme.rawValue
        components.host = host
        components.port = port
        components.path = path
        return components.url
    }

    /// Parses an SMB URL without ever retaining user info, query values, or fragments.
    /// macOS owns the credential prompt; credentials are intentionally not representable
    /// in `RemoteLocation`.
    init(smbURL: URL) throws {
        guard smbURL.scheme?.lowercased() == RemoteProtocol.smb.rawValue,
              let host = smbURL.host,
              !host.isEmpty,
              smbURL.user == nil,
              smbURL.password == nil,
              smbURL.query == nil,
              smbURL.fragment == nil else {
            throw SMBConnectionError.invalidLocation
        }

        let components = smbURL.path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw SMBConnectionError.invalidLocation
        }
        try self.init(
            scheme: .smb,
            host: host,
            port: smbURL.port,
            path: components.isEmpty ? "/" : "/" + components.joined(separator: "/")
        )
    }

}

struct SessionCredentials: Sendable {
    let username: String
    let password: String

    init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

struct RemoteURL: Hashable, Sendable {
    let location: RemoteLocation
    let path: String

    init(location: RemoteLocation, path: String = "/") throws {
        self.location = location
        let normalized = try RemotePath.absolute(path)
        // Validate path components rather than resolving them locally: remote paths
        // belong to the server namespace and must not inherit macOS path semantics.
        let components = RemotePath.components(normalized)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw RemoteURLError.invalidPath
        }
        self.path = normalized
    }
}

enum RemoteURLError: LocalizedError, Equatable {
    case invalidPath
    case unsafeName(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath: L10n.string("remote.error.invalidPath")
        case .unsafeName(let name): L10n.string("remote.error.unsafeName", name.debugDescription)
        }
    }
}

struct RemoteEntry: Identifiable, Hashable, Sendable {
    let name: String
    let isDirectory: Bool
    let size: Int64?
    let modified: Date?

    let isRegularFile: Bool
    /// The entry itself is a symbolic link: never a folder or a regular file here (#44).
    /// Only an explicit Return or a selected download follows it (#190).
    let isSymbolicLink: Bool
    /// The permission bits (`& 0o7777`) where the protocol reports them: SFTP `stat` only (#219).
    let permissions: mode_t?

    init(name: String, isDirectory: Bool, size: Int64?, modified: Date?, isRegularFile: Bool? = nil, isSymbolicLink: Bool = false,
         permissions: mode_t? = nil) {
        self.name = name
        self.permissions = permissions
        self.isDirectory = isDirectory && !isSymbolicLink
        self.size = size
        self.modified = modified
        self.isRegularFile = !isSymbolicLink && (isRegularFile ?? !isDirectory)
        self.isSymbolicLink = isSymbolicLink
    }

    var id: String { name }
}

/// One server directory. Names that are not UTF-8, cannot be used safely
/// (`RemotePath.validateName`) or belong to records that cannot be read are
/// skipped and counted; they are never listed, so they can never be the target
/// of an operation.
struct RemoteListing: Sendable, Equatable, ExpressibleByArrayLiteral {
    var entries: [RemoteEntry] = []
    var skippedCount = 0
    /// Skipped records whose name could not be read at all, so a lookup by name
    /// cannot rule them out. Every other skipped name differs from any valid name.
    var unreadableCount = 0
    /// False for an FTP LIST answer: a server without MLSD. Its names and types
    /// are a best effort, never an exact lookup.
    var isExact = true

    init(entries: [RemoteEntry] = [], skippedCount: Int = 0, unreadableCount: Int = 0, isExact: Bool = true) {
        self.entries = entries
        self.skippedCount = skippedCount
        self.unreadableCount = unreadableCount
        self.isExact = isExact
    }

    init(arrayLiteral entries: RemoteEntry...) { self.init(entries: entries) }

    /// Every entry of `directory`, or an error naming it. Tree copies and
    /// deletions use only this, so they never treat a partial folder as complete.
    func completeEntries(of directory: String) throws -> [RemoteEntry] {
        guard isExact else { throw FTPConnectionError.exactLookupUnavailable }
        guard skippedCount == 0 else { throw RemoteListingError.incomplete(directory, skippedCount) }
        return entries
    }

    /// Entries for a lookup by a valid name. A skipped name that was read differs
    /// from any valid name; an unreadable record could be the same item.
    func lookupEntries(of directory: String) throws -> [RemoteEntry] {
        guard unreadableCount == 0 else { throw RemoteListingError.incomplete(directory, skippedCount) }
        return entries
    }
}

/// A link the user opened or selected that does not lead where it was used (#190).
enum RemoteLinkError: LocalizedError, Equatable {
    /// Return on a link whose target cannot be listed as a folder.
    case notFolder(String)
    /// A selected link to a folder: it is never copied recursively.
    case targetIsFolder(String)
    /// A selected link that is broken or leads to something other than a regular file.
    case targetNotFile(String)

    var errorDescription: String? {
        switch self {
        case .notFolder(let name): L10n.string("remote.link.notFolder", name)
        case .targetIsFolder(let name): L10n.string("remote.link.targetIsFolder", name)
        case .targetNotFile(let name): L10n.string("remote.link.targetNotFile", name)
        }
    }
}

enum RemoteListingError: LocalizedError, Equatable {
    case incomplete(String, Int)

    var errorDescription: String? {
        switch self {
        case .incomplete(let directory, let count): L10n.string("remote.listing.incomplete", directory, count)
        }
    }
}

struct RemoteSession: Hashable, Sendable {
    let id: UUID
    let location: RemoteLocation
    let username: String?

    init(location: RemoteLocation, username: String? = nil) {
        self.username = username
        self.id = UUID()
        self.location = location
    }
}

struct TransferResult: Sendable, Equatable {
    let destination: URL
    let byteCount: Int64
}

struct FTPConnectionOptions: Sendable, Equatable {
    var timeout: Duration = .seconds(30)
    var passiveMode = true
    var allowInsecureFTP = false

    init(timeout: Duration = .seconds(30), passiveMode: Bool = true, allowInsecureFTP: Bool = false) {
        self.timeout = timeout
        self.passiveMode = passiveMode
        self.allowInsecureFTP = allowInsecureFTP
    }
}

struct SMBConnectionOptions: Sendable, Equatable {
    var timeout: Duration

    init(timeout: Duration = .seconds(30)) {
        self.timeout = timeout
    }
}

protocol RemoteFileProvider: Sendable {
    func connect(to location: RemoteLocation, credentials: SessionCredentials) async throws -> RemoteSession
    func list(_ directory: RemoteURL, session: RemoteSession) async throws -> [RemoteEntry]
    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL) async throws -> TransferResult
    func disconnect(_ session: RemoteSession) async
}

enum FTPConnectionError: LocalizedError, Equatable {
    case invalidLocation
    case invalidPort
    case plainFTPRequiresConfirmation
    case unsupportedDirectoryListing
    case notConnected
    case authenticationFailed
    case timedOut
    case cancelled
    case activeModeFailed
    case transferDenied
    case localDestinationInvalid
    case destinationExists(URL)
    case directoryListingFailed
    case directoryListingTooLarge
    case downloadFailed
    case uploadFailed
    case curlUnavailable
    case transportFailed(Int32)
    case unsupportedMutation
    case remoteNameCollision(String)
    case remoteDirectoryCollision(String)
    case uploadTargetAmbiguous(String)
    case remoteEntryUnavailable(String)
    case remoteFileOnly
    case remoteCommandFailed(Int32)
    case renameUnavailable
    /// The server rejected MLSD, so it cannot look up a name exactly.
    case exactLookupUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidLocation: L10n.string("ftp.error.invalidLocation")
        case .invalidPort: L10n.string("ftp.error.invalidPort")
        case .plainFTPRequiresConfirmation: L10n.string("ftp.error.insecureConfirmation")
        case .unsupportedDirectoryListing: L10n.string("ftp.error.listingUnavailable")
        case .notConnected: L10n.string("ftp.error.notConnected")
        case .authenticationFailed: L10n.string("ftp.error.authentication")
        case .timedOut: L10n.string("ftp.error.timeout")
        case .cancelled: L10n.string("ftp.error.cancelled")
        case .activeModeFailed: L10n.string("ftp.error.activeModeFailed")
        case .transferDenied: L10n.string("ftp.error.transferDenied")
        case .localDestinationInvalid: L10n.string("ftp.error.localDestination")
        case .destinationExists(let url): L10n.string("file.error.destinationExists", url.lastPathComponent)
        case .directoryListingFailed: L10n.string("ftp.error.listing")
        case .directoryListingTooLarge: L10n.string("ftp.error.listingTooLarge")
        case .downloadFailed: L10n.string("ftp.error.download")
        case .uploadFailed: L10n.string("ftp.upload.failed")
        case .curlUnavailable: L10n.string("ftp.error.backendUnavailable")
        case .transportFailed(let code):
            switch code {
            case 7, 18, 28, 52, 55, 56: L10n.string("ftp.error.interrupted")
            case 60: L10n.string("ftp.error.certificate")
            default: L10n.string("ftp.error.transport", code)
            }
        case .unsupportedMutation: L10n.string("ftp.mutation.unsupported")
        case .remoteNameCollision(let name): L10n.string("ftp.mutation.collision", name)
        case .remoteDirectoryCollision(let name): L10n.string("ftp.upload.directoryCollision", name)
        case .uploadTargetAmbiguous(let name): L10n.string("ftp.upload.ambiguous", name)
        case .remoteEntryUnavailable(let name): L10n.string("ftp.mutation.missing", name)
        case .remoteFileOnly: L10n.string("ftp.mutation.fileOnly")
        case .remoteCommandFailed(let code): L10n.string("ftp.mutation.failed", code)
        case .renameUnavailable: L10n.string("ftp.rename.unavailable")
        case .exactLookupUnavailable: L10n.string("ftp.error.exactLookupUnavailable")
        }
    }
}

enum SMBConnectionError: LocalizedError, Equatable {
    case invalidLocation
    case invalidPort
    case systemFlowFailed
    case systemMountPermissionDenied
    case notMounted
    case pathEscapesMount
    case notConnected
    case directoryListingFailed
    case timedOut
    case cancelled
    case remoteWriteDenied

    var errorDescription: String? {
        switch self {
        case .invalidLocation: L10n.string("smb.error.invalidLocation")
        case .invalidPort: L10n.string("smb.error.invalidPort")
        case .systemFlowFailed: L10n.string("smb.error.systemFlow")
        case .systemMountPermissionDenied: L10n.string("smb.error.mountPermission")
        case .notMounted: L10n.string("smb.error.notMounted")
        case .pathEscapesMount: L10n.string("smb.error.pathEscapesMount")
        case .notConnected: L10n.string("smb.error.notConnected")
        case .directoryListingFailed: L10n.string("smb.error.listing")
        case .timedOut: L10n.string("smb.error.timeout")
        case .cancelled: L10n.string("smb.error.cancelled")
        case .remoteWriteDenied: L10n.string("smb.error.writeDenied")
        }
    }
}
