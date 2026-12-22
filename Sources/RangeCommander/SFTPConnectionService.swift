import Foundation
import Darwin
import CryptoKit
import LibSSH2Bridge

enum SFTPAuthenticationCredential: Sendable {
    case password(String)
    case privateKey(Data, passphrase: String?)
    /// The SSH agent listening at this socket path; nil when there is none (#220).
    case agent(socketPath: String?)
}

/// The one place the app reads `SSH_AUTH_SOCK` (#220). Tests inject their own agent's path
/// through `SFTPConnectionManagerModel.agentSocketPath` instead.
enum SFTPAgentSocket {
    static func fromEnvironment() -> String? {
        guard let path = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !path.isEmpty else { return nil }
        return path
    }
}

enum SFTPPrivateKeyParser {
    static func authenticationMethod(username: String, data: Data, passphrase: String?) throws -> SFTPAuthenticationCredential {
        let result = data.withUnsafeBytes { bytes in
            (passphrase ?? "").withCString { rc_sftp_validate_private_key(bytes.baseAddress, bytes.count, $0) }
        }
        if let error = error(forValidationResult: result, data: data, passphrase: passphrase) { throw error }
        return .privateKey(data, passphrase: passphrase)
    }

    /// Why the pinned decoder refused a key: an unsupported key, a missing or wrong passphrase,
    /// or a damaged file. Only the unencrypted framing is read, never key material. nil for 0.
    static func error(forValidationResult result: Int32, data: Data, passphrase: String?) -> SFTPConnectionError? {
        let missingPassphrase = passphrase?.isEmpty ?? true
        switch Int(result) {
        case 0: return nil
        case RC_SFTP_KEY_UNSUPPORTED: return .privateKeyUnsupported
        case RC_SFTP_KEY_PASSPHRASE: return missingPassphrase ? .privateKeyPassphraseRequired : .privateKeyPassphraseWrong
        case RC_SFTP_INVALID_KEY: break
        // RC_SFTP_KEY_DAMAGED: the bridge refused a broken OpenSSH frame before decoding.
        default: return .invalidPrivateKey
        }
        switch SFTPPrivateKeyFile(data) {
        case .unreadable: return .invalidPrivateKey
        case .unsupportedFormat: return .privateKeyUnsupported
        case .openSSH(let cipher, let kdf, let keyType):
            guard SFTPPrivateKeyFile.usableKeyTypes.contains(keyType),
                  SFTPPrivateKeyFile.openSSHCiphers.contains(cipher), ["none", "bcrypt"].contains(kdf) else { return .privateKeyUnsupported }
            // An encrypted key that fails to decode: OpenSSH itself cannot tell a wrong
            // passphrase from damaged ciphertext either.
            guard cipher != "none" else { return .invalidPrivateKey }
            return missingPassphrase ? .privateKeyPassphraseRequired : .privateKeyPassphraseWrong
        case .pem(let encryption, let wellFormed):
            switch encryption {
            case .traditional(let cipher):
                guard let cipher, SFTPPrivateKeyFile.pemCiphers.contains(cipher) else { return .privateKeyUnsupported }
                return missingPassphrase ? .privateKeyPassphraseRequired : .privateKeyPassphraseWrong
            case .pkcs8 where missingPassphrase: return .privateKeyPassphraseRequired
            case .pkcs8, .none:
                // Intact DER the decoder refused holds another algorithm, curve or cipher.
                return wellFormed ? .privateKeyUnsupported : .invalidPrivateKey
            }
        }
    }
}

/// The unencrypted framing of a private key file, to explain a refusal: the OpenSSH
/// container's magic, cipher, KDF and public key type, or a PEM file's label and headers.
/// Every length is bounded and checked; no key material or cipher is parsed.
private enum SFTPPrivateKeyFile {
    enum PEMEncryption { case none, traditional(cipher: String?), pkcs8 }
    case openSSH(cipher: String, kdf: String, keyType: String)
    case pem(PEMEncryption, wellFormedDER: Bool)
    case unsupportedFormat
    case unreadable

    static let usableKeyTypes: Set = ["ssh-rsa", "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"]
    /// The OpenSSH key ciphers the pinned libssh2 1.11.1 with OpenSSL 3.5.8 (no-legacy) decrypts.
    static let openSSHCiphers: Set = ["none", "aes128-ctr", "aes192-ctr", "aes256-ctr", "aes128-cbc", "aes192-cbc", "aes256-cbc",
                                      "aes128-gcm@openssh.com", "aes256-gcm@openssh.com", "3des-cbc"]
    /// Traditional PEM ciphers (`DEK-Info`) outside OpenSSL's legacy provider.
    static let pemCiphers: Set = ["AES-128-CBC", "AES-192-CBC", "AES-256-CBC", "DES-EDE3-CBC"]

    init(_ data: Data) {
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else { self = .unreadable; return }
        if text.hasPrefix("PuTTY-User-Key-File-") || text.contains("---- BEGIN SSH2 ENCRYPTED PRIVATE KEY ----") {
            self = .unsupportedFormat; return
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let begin = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") && $0.hasSuffix(" PRIVATE KEY-----") }) else {
            self = .unreadable; return
        }
        let label = String(lines[begin].dropFirst("-----BEGIN ".count).dropLast("-----".count))
        guard ["OPENSSH PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY"].contains(label) else {
            self = .unsupportedFormat; return
        }
        guard let end = lines[(begin + 1)...].firstIndex(of: "-----END \(label)-----") else { self = .unreadable; return }
        var body = lines[(begin + 1)..<end]
        var headers: [String: String] = [:]
        while let line = body.first, let colon = line.firstIndex(of: ":") {
            headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            body = body.dropFirst()
        }
        let decoded = Data(base64Encoded: body.joined())
        switch label {
        case "OPENSSH PRIVATE KEY":
            var reader = SSHWireReader(decoded ?? Data())
            guard reader.bytes(15) == Data("openssh-key-v1\0".utf8),
                  let cipher = reader.string(limit: 64), let kdf = reader.string(limit: 64),
                  reader.blob(limit: 4096) != nil, reader.uint32() == 1,
                  let publicKey = reader.blob(limit: 16384) else { self = .unreadable; return }
            var publicReader = SSHWireReader(publicKey)
            guard let keyType = publicReader.string(limit: 64) else { self = .unreadable; return }
            self = .openSSH(cipher: cipher, kdf: kdf, keyType: keyType)
        default:
            let encryption: PEMEncryption = if label == "ENCRYPTED PRIVATE KEY" { .pkcs8 }
                else if headers["Proc-Type"]?.contains("ENCRYPTED") == true {
                    .traditional(cipher: headers["DEK-Info"]?.split(separator: ",").first.map { String($0).uppercased() })
                } else { .none }
            self = .pem(encryption, wellFormedDER: decoded.map(Self.isSingleDERSequence) ?? false)
        }
    }

    /// One DER SEQUENCE whose length covers exactly the decoded bytes.
    private static func isSingleDERSequence(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, bytes[0] == 0x30 else { return false }
        if bytes[1] < 0x80 { return 2 + Int(bytes[1]) == bytes.count }
        let count = Int(bytes[1] & 0x7f)
        guard (1...4).contains(count), bytes.count >= 2 + count else { return false }
        let length = bytes[2..<(2 + count)].reduce(0) { $0 << 8 | Int($1) }
        return 2 + count + length == bytes.count
    }
}

/// Bounded reads of SSH wire encoding (RFC 4251): a short or oversized field returns nil.
private struct SSHWireReader {
    private let storage: [UInt8]
    private var offset = 0
    init(_ data: Data) { storage = [UInt8](data) }

    mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, storage.count - offset >= count else { return nil }
        defer { offset += count }
        return Data(storage[offset..<(offset + count)])
    }
    mutating func uint32() -> UInt32? {
        bytes(4).map { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
    }
    mutating func blob(limit: Int) -> Data? {
        guard let length = uint32(), length <= limit else { return nil }
        return bytes(Int(length))
    }
    mutating func string(limit: Int) -> String? {
        blob(limit: limit).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// The SSH wire blob is identical to NIOSSH's stored OpenSSH public-key representation.
/// No migration or trust reset is needed for existing Keychain entries.
public struct SFTPHostKey: Sendable, Equatable {
    let wireData: Data
    let algorithm: String

    init(wireData: Data) throws {
        guard wireData.count >= 4 else { throw SFTPConnectionError.hostKeyNotCaptured }
        let count = wireData.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard count > 0, Int(count) <= wireData.count - 4,
              let algorithm = String(data: wireData.subdata(in: 4..<(4 + Int(count))), encoding: .utf8),
              ["ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"].contains(algorithm) else {
            throw SFTPConnectionError.hostKeyNotCaptured
        }
        self.wireData = wireData
        self.algorithm = algorithm
    }

    public init(openSSHPublicKey: String) throws {
        let fields = openSSHPublicKey.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count >= 2, let data = Data(base64Encoded: String(fields[1])) else {
            throw SFTPConnectionError.hostKeyNotCaptured
        }
        try self.init(wireData: data)
        guard algorithm == fields[0] else { throw SFTPConnectionError.hostKeyNotCaptured }
    }
}

extension String {
    init(openSSHPublicKey key: SFTPHostKey) { self = key.algorithm + " " + key.wireData.base64EncodedString() }
}

public struct SFTPRemoteEntry: Sendable, Equatable {
    public let name: String
    public let size: UInt64?
    public let isDirectory: Bool
    public let isRegularFile: Bool
    public var modified: Date? = nil
    public var isSymbolicLink = false
}

private func keepsSFTPSession(_ error: Error) -> Bool {
    switch error {
    case is SFTPDrainingCancellation, FileManagerError.writeFailed, FileManagerError.readFailed: true
    case let failure as SFTPConnectionError: failure.preservesSession
    default: false
    }
}

public enum SFTPConnectionError: Error, Equatable, LocalizedError {
    case notConnected, invalidRemoteName, destinationAlreadyExists, remoteEntryIsNotARegularFile
    /// `invalidPrivateKey`: a damaged file or not a private key at all (#220).
    case incompleteRemoteUpload, hostKeyNotCaptured, invalidPrivateKey, invalidDownloadDestination
    case privateKeyUnsupported, privateKeyPassphraseRequired, privateKeyPassphraseWrong
    case agentUnavailable, agentHasNoIdentities, agentIdentitiesRejected
    case invalidDownloadChunk, downloadSizeChanged, invalidRemotePath, remoteEntryMissing, remoteMutationsUnsupported
    case permissionDenied, refused, serverNoSpace, quotaExceeded, operationUnsupported
    case authenticationFailed, timedOut, transportFailed

    public var errorDescription: String? {
        switch self {
        case .notConnected: L10n.string("sftp.error.notConnected")
        case .invalidRemoteName: L10n.string("sftp.error.invalidName")
        case .permissionDenied: L10n.string("sftp.error.permissionDenied")
        case .refused: L10n.string("sftp.error.refused")
        case .serverNoSpace: L10n.string("sftp.error.serverNoSpace")
        case .quotaExceeded: L10n.string("sftp.error.quotaExceeded")
        case .operationUnsupported: L10n.string("sftp.error.operationUnsupported")
        case .destinationAlreadyExists: L10n.string("sftp.error.collision")
        case .remoteEntryIsNotARegularFile: L10n.string("sftp.error.regularFileOnly")
        case .incompleteRemoteUpload: L10n.string("sftp.error.incompleteUpload")
        case .hostKeyNotCaptured: L10n.string("sftp.error.hostKeyUnavailable")
        case .invalidPrivateKey: L10n.string("sftp.error.privateKeyDamaged")
        case .privateKeyUnsupported: L10n.string("sftp.error.privateKeyUnsupported")
        case .privateKeyPassphraseRequired: L10n.string("sftp.error.privateKeyPassphraseRequired")
        case .privateKeyPassphraseWrong: L10n.string("sftp.error.privateKeyPassphraseWrong")
        case .agentUnavailable: L10n.string("sftp.error.agentUnavailable")
        case .agentHasNoIdentities: L10n.string("sftp.error.agentNoIdentities")
        case .agentIdentitiesRejected: L10n.string("sftp.error.agentRejected")
        case .invalidDownloadDestination: L10n.string("sftp.error.downloadDestination")
        case .invalidDownloadChunk: L10n.string("sftp.error.downloadChunk")
        case .downloadSizeChanged: L10n.string("sftp.error.downloadSizeChanged")
        case .invalidRemotePath: L10n.string("sftp.error.invalidPath")
        case .remoteEntryMissing: L10n.string("sftp.error.missingEntry")
        case .remoteMutationsUnsupported: L10n.string("sftp.error.mutationsUnsupported")
        case .authenticationFailed: L10n.string("sftp.error.authenticationFailed")
        case .timedOut: L10n.string("sftp.error.timedOut")
        case .transportFailed: L10n.string("sftp.error.transportFailed")
        }
    }

    fileprivate var preservesSession: Bool {
        switch self {
        case .permissionDenied, .refused, .serverNoSpace, .quotaExceeded, .operationUnsupported: true
        case .destinationAlreadyExists, .remoteEntryMissing, .remoteEntryIsNotARegularFile, .invalidRemoteName: true
        default: false
        }
    }

    fileprivate static func check(_ result: Int32) throws {
        switch Int(result) {
        case 0: return
        case RC_SFTP_CANCELLED: throw CancellationError()
        case RC_SFTP_CANCELLED_USABLE: throw SFTPDrainingCancellation()
        case RC_SFTP_TIMEOUT: throw Self.timedOut
        case RC_SFTP_AUTH: throw Self.authenticationFailed
        case RC_SFTP_HOST_KEY: throw Self.hostKeyNotCaptured
        case RC_SFTP_INVALID_KEY: throw Self.invalidPrivateKey
        case RC_SFTP_KEY_UNSUPPORTED: throw Self.privateKeyUnsupported
        case RC_SFTP_KEY_DAMAGED: throw Self.invalidPrivateKey
        case RC_SFTP_KEY_PASSPHRASE: throw Self.privateKeyPassphraseWrong
        case RC_SFTP_AGENT_UNAVAILABLE: throw Self.agentUnavailable
        case RC_SFTP_AGENT_EMPTY: throw Self.agentHasNoIdentities
        case RC_SFTP_AGENT_REJECTED: throw Self.agentIdentitiesRejected
        case RC_SFTP_PERMISSION_DENIED: throw Self.permissionDenied
        case RC_SFTP_REFUSED: throw Self.refused
        case RC_SFTP_SERVER_NO_SPACE: throw Self.serverNoSpace
        case RC_SFTP_QUOTA_EXCEEDED: throw Self.quotaExceeded
        case RC_SFTP_UNSUPPORTED: throw Self.operationUnsupported
        case RC_SFTP_COLLISION: throw Self.destinationAlreadyExists
        case RC_SFTP_NOT_REGULAR: throw Self.remoteEntryIsNotARegularFile
        case RC_SFTP_SIZE_CHANGED: throw Self.downloadSizeChanged
        case RC_SFTP_INCOMPLETE: throw Self.incompleteRemoteUpload
        case RC_SFTP_NOT_CONNECTED: throw Self.notConnected
        case RC_SFTP_MISSING: throw Self.remoteEntryMissing
        default: throw Self.transportFailed
        }
    }
}

/// One queue owns a session for its whole lifetime. Libssh2 requests are never
/// interleaved, including EAGAIN retries, disposal and cancellation recovery.
private struct SFTPQueuedCancellation: Error {}
/// A cancelled download or upload that no longer uses its local descriptor. Its session
/// drains on the queue and stays, unless the transport reports it lost (#217).
private struct SFTPDrainingCancellation: Error {}

/// Resumes its continuation once: early, when a cancelled transfer releases its
/// descriptor, or when the queue block ends.
private final class SFTPResumption<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
    /// False when the caller had already been resumed.
    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
        return pending != nil
    }
}

private let sftpReleasedCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    Unmanaged<SFTPReleaseHandler>.fromOpaque(context).takeUnretainedValue().fire()
}

private final class SFTPReleaseHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    func set(_ action: @escaping @Sendable () -> Void) { lock.lock(); self.action = action; lock.unlock() }
    func fire() {
        lock.lock(); let action = action; self.action = nil; lock.unlock()
        action?()
    }
}

private final class SFTPTransport: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rangecommander.sftp", qos: .userInitiated)
    private var connection: OpaquePointer?
    private let operationLock = NSLock()
    private var operations: [ObjectIdentifier: Operation] = [:]
    private var closed = false
    private var onOperationQueued: (@Sendable () -> Void)?
    /// Told when a drain after an early resumed cancellation discarded the session (#217).
    private var onSessionLost: (@Sendable () -> Void)?
    /// Queue-confined: when the last request finished.
    private var lastRequest = ContinuousClock.now

    enum KeepAliveResult { case sent, skipped, failed }

    func setOperationQueuedHandler(_ handler: (@Sendable () -> Void)?) {
        operationLock.lock()
        onOperationQueued = handler
        operationLock.unlock()
    }

    func setSessionLostHandler(_ handler: (@Sendable () -> Void)?) {
        operationLock.lock()
        onSessionLost = handler
        operationLock.unlock()
    }

    private var sessionLostHandler: (@Sendable () -> Void)? {
        operationLock.lock(); defer { operationLock.unlock() }
        return onSessionLost
    }

    private func takeOperationQueuedHandler() -> (@Sendable () -> Void)? {
        operationLock.lock()
        let handler = onOperationQueued
        onOperationQueued = nil
        operationLock.unlock()
        return handler
    }

    private func register(_ operation: Operation) throws {
        operationLock.lock(); defer { operationLock.unlock() }
        guard !closed else { throw SFTPConnectionError.notConnected }
        operations[ObjectIdentifier(operation)] = operation
    }

    private func unregister(_ operation: Operation) {
        operationLock.lock(); defer { operationLock.unlock() }
        operations.removeValue(forKey: ObjectIdentifier(operation))
    }

    /// Aborts every operation, a draining transfer too, so that disposal never waits for it.
    private func abortOperations() {
        operationLock.lock(); defer { operationLock.unlock() }
        closed = true
        for operation in operations.values { operation.abort() }
    }

    private final class Operation: @unchecked Sendable {
        let pointer: OpaquePointer
        let progress = NetworkTransferProgress.current.map(NetworkProgressContext.init)
        let released = SFTPReleaseHandler()
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        init(timeout: Int64) throws {
            guard let pointer = rc_sftp_operation_create(timeout) else { throw SFTPConnectionError.transportFailed }
            self.pointer = pointer
            if let progress { rc_sftp_operation_progress(pointer, networkProgressCallback, Unmanaged.passUnretained(progress).toOpaque()) }
            rc_sftp_operation_released(pointer, sftpReleasedCallback, Unmanaged.passUnretained(released).toOpaque())
        }
        deinit { rc_sftp_operation_destroy(pointer) }
        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
            rc_sftp_operation_cancel(pointer)
        }
        func abort() {
            lock.lock(); cancelled = true; lock.unlock()
            rc_sftp_operation_abort(pointer)
        }
    }

    deinit {
        // Outstanding queue blocks retain self. Disposal therefore cannot race an operation.
        if let connection {
            queue.async { rc_sftp_destroy(connection) }
        }
    }

    func close() async {
        abortOperations()
        await withCheckedContinuation { continuation in
            queue.async {
                if let connection = self.connection { rc_sftp_destroy(connection) }
                self.connection = nil
                continuation.resume()
            }
        }
    }

    /// A cancelled download or upload resumes its caller with `SFTPDrainingCancellation` as
    /// soon as the bridge no longer uses its descriptor, and drains on this queue: later
    /// requests wait for it. Whether the session stays depends only on the bridge's result.
    func perform<T: Sendable>(timeout: Int64, _ body: @escaping @Sendable (OpaquePointer, OpaquePointer) throws -> T) async throws -> T {
        let operation = try Operation(timeout: timeout)
        try register(operation)
        return try await withTaskCancellationHandler {
            if Task.isCancelled { unregister(operation); throw SFTPQueuedCancellation() }
            return try await withCheckedThrowingContinuation { continuation in
                let resumption = SFTPResumption(continuation)
                queue.async {
                    // Registered until the bridge returns, so that `close()` can abort a drain.
                    defer { self.unregister(operation) }
                    // A cancelled request which has not touched libssh2 must not
                    // discard a session used by a preceding transfer.
                    guard !operation.isCancelled else { resumption.resume(with: .failure(SFTPQueuedCancellation())); return }
                    rc_sftp_operation_begin(operation.pointer)
                    operation.released.set { resumption.resume(with: .failure(SFTPDrainingCancellation())) }
                    defer { self.lastRequest = .now }
                    do {
                        if self.connection == nil { self.connection = rc_sftp_create() }
                        guard let connection = self.connection else { throw SFTPConnectionError.transportFailed }
                        resumption.resume(with: .success(try body(connection, operation.pointer)))
                    } catch {
                        // Interrupted protocol state and handles cannot be reused. Closing the
                        // socket releases them without unlinking any remote pathname.
                        let preserved = keepsSFTPSession(error)
                        if !preserved {
                            if let connection = self.connection { rc_sftp_destroy(connection) }
                            self.connection = nil
                        }
                        // A caller resumed early learns only through the service that its session is gone.
                        if !resumption.resume(with: .failure(error)), !preserved { self.sessionLostHandler?() }
                    }
                }
                self.takeOperationQueuedHandler()?()
            }
        } onCancel: { operation.cancel() }
    }

    /// Runs on the request queue, so it never overlaps a request. Unlike `perform`, it never
    /// opens a connection, and it skips a session that a request used within `recent`.
    /// A failure discards the session, as an interrupted request does.
    func keepAlive(timeout: Int64, skippingRequestsWithin recent: Duration) async -> KeepAliveResult {
        guard let operation = try? Operation(timeout: timeout), (try? register(operation)) != nil else { return .skipped }
        defer { unregister(operation) }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard !operation.isCancelled, let connection = self.connection,
                      ContinuousClock.now - self.lastRequest >= recent else {
                    continuation.resume(returning: .skipped); return
                }
                rc_sftp_operation_begin(operation.pointer)
                guard rc_sftp_keepalive(connection, operation.pointer) == 0 else {
                    rc_sftp_destroy(connection)
                    self.connection = nil
                    continuation.resume(returning: .failed); return
                }
                continuation.resume(returning: .sent)
            }
        }
    }
}

public actor SFTPConnectionService {
    private var transport: SFTPTransport? {
        didSet { if transport !== oldValue { scheduleKeepAlive() } }
    }
    /// Exists only while a session does (#216).
    private var keepAliveTask: Task<Void, Never>?
    private var keepAliveRuns = 0
    private var onDisconnected: (@MainActor @Sendable () -> Void)?
    private var rootPath = "/"
    private var generation: UInt64 = 0
    private let timeoutMilliseconds: Int64
    /// How often an idle session sends an SSH keep-alive (#216).
    private let keepAliveInterval: Duration

    /// Where this connection gets the quarantine of its downloads.
    nonisolated let quarantine: FileQuarantineSource

    // Short deterministic deadlines for a disposable stalled-server fixture.
    init(quarantine: FileQuarantineSource, timeoutMilliseconds: Int64 = 30_000, keepAliveInterval: Duration = .seconds(30)) {
        self.quarantine = quarantine
        self.timeoutMilliseconds = timeoutMilliseconds
        self.keepAliveInterval = keepAliveInterval
    }

    deinit { keepAliveTask?.cancel() }

    public static func observeHostKey(host: String, port: Int, preferredKey: SFTPHostKey? = nil) async throws -> SFTPHostKey {
        guard (1...65535).contains(port), !host.contains("\0") else { throw SFTPConnectionError.transportFailed }
        if let preferredKey {
            let algorithm = preferredKey.algorithm == "ssh-rsa" ? "rsa-sha2-512,rsa-sha2-256,ssh-rsa" : preferredKey.algorithm
            do { return try await observeHostKey(host: host, port: port, algorithm: algorithm) }
            catch SFTPConnectionError.transportFailed { /* The trusted algorithm may have disappeared. */ }
            catch SFTPConnectionError.hostKeyNotCaptured { /* Observe the replacement without authenticating. */ }
        }
        return try await observeHostKey(host: host, port: port, algorithm: "")
    }

    private static func observeHostKey(host: String, port: Int, algorithm: String) async throws -> SFTPHostKey {
        let transport = SFTPTransport()
        do {
            return try await transport.perform(timeout: 30_000) { connection, operation in
                try SFTPConnectionError.check(rc_sftp_observe(connection, host, Int32(port), algorithm, operation))
                var length = 0
                guard let pointer = rc_sftp_host_key(connection, &length) else { throw SFTPConnectionError.hostKeyNotCaptured }
                return try SFTPHostKey(wireData: Data(bytes: pointer, count: length))
            }
        } catch is SFTPQueuedCancellation {
            throw CancellationError()
        }
    }

    public static func fingerprint(of key: SFTPHostKey) -> String {
        let digest = SHA256.hash(data: key.wireData)
        return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    public var isConnected: Bool { transport != nil }

    func setDisconnectionHandler(_ handler: @escaping @MainActor @Sendable () -> Void) async {
        onDisconnected = handler
        if transport == nil { await handler() }
    }

    func setOperationQueuedObserverForTesting(_ handler: (@Sendable () -> Void)?) {
        transport?.setOperationQueuedHandler(handler)
    }

    /// How many keep-alives reached libssh2, and whether one is scheduled.
    var keepAliveStateForTesting: (runs: Int, scheduled: Bool) { (keepAliveRuns, keepAliveTask != nil) }

    /// One task per session. It holds neither the service nor the session while it waits.
    private func scheduleKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        guard let client = transport else { return }
        let interval = keepAliveInterval
        keepAliveTask = Task { [weak self, weak client] in
            while true {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let service = self, let client else { return }
                let keepGoing = await service.keepAlive(client)
                guard keepGoing else { return }
            }
        }
    }

    /// Returns false when the keep-alive of `client` should stop.
    private func keepAlive(_ client: SFTPTransport) async -> Bool {
        guard transport === client else { return false }
        // A request answers pending server messages as well, so a recent one is enough.
        let result = await client.keepAlive(timeout: min(timeoutMilliseconds, 10_000),
                                            skippingRequestsWithin: keepAliveInterval / 2)
        if result != .skipped { keepAliveRuns += 1 }
        guard result == .failed else { return transport === client }
        // As in `closeIfUnusable`: the panel shows at once that its session is gone, unless it reconnected meanwhile.
        let wasActive = transport === client
        if wasActive { transport = nil }
        await client.close()
        if wasActive, transport == nil { await onDisconnected?() }
        return false
    }

    public func connect(host: String, port: Int = 22, username: String, password: String,
                        trustedHostKey: SFTPHostKey, rootPath: String = "/") async throws {
        try await connect(host: host, port: port, username: username, credential: .password(password),
                          trustedHostKey: trustedHostKey, rootPath: rootPath)
    }

    func connect(host: String, port: Int = 22, username: String, credential: SFTPAuthenticationCredential,
                 trustedHostKey: SFTPHostKey, rootPath: String = "/") async throws {
        await disconnect()
        let currentGeneration = generation
        let normalizedRoot = try Self.normalizedRemotePath(rootPath)
        guard (1...65535).contains(port), !host.contains("\0"), !username.contains("\0") else { throw SFTPConnectionError.transportFailed }
        let pending = SFTPTransport()
        try await pending.perform(timeout: timeoutMilliseconds) { connection, operation in
            try trustedHostKey.wireData.withUnsafeBytes { trusted in
                let result: Int32
                switch credential {
                case .password(let password):
                    result = rc_sftp_connect(connection, host, Int32(port), username, password, password.utf8.count, nil, 0, nil,
                                             trusted.baseAddress, trusted.count, operation)
                case .privateKey(let data, let passphrase):
                    result = data.withUnsafeBytes { key in
                        (passphrase ?? "").withCString {
                            rc_sftp_connect(connection, host, Int32(port), username, nil, 0, key.baseAddress, key.count, $0,
                                             trusted.baseAddress, trusted.count, operation)
                        }
                    }
                    // The same explanation as at import, after the host key check.
                    if [RC_SFTP_INVALID_KEY, RC_SFTP_KEY_UNSUPPORTED, RC_SFTP_KEY_PASSPHRASE, RC_SFTP_KEY_DAMAGED].contains(Int(result)),
                       let error = SFTPPrivateKeyParser.error(forValidationResult: result, data: data, passphrase: passphrase) {
                        throw error
                    }
                case .agent(let socketPath):
                    result = rc_sftp_connect_agent(connection, host, Int32(port), username, socketPath,
                                                   trusted.baseAddress, trusted.count, operation)
                }
                try SFTPConnectionError.check(result)
            }
        }
        guard currentGeneration == generation, !Task.isCancelled else {
            await pending.close()
            throw CancellationError()
        }
        pending.setSessionLostHandler { [weak self, weak pending] in
            guard let self, let pending else { return }
            Task { await self.sessionLost(pending) }
        }
        transport = pending
        self.rootPath = normalizedRoot
    }

    /// A cancelled transfer whose session could not drain: as in `closeIfUnusable`, the
    /// panel shows at once that its session is gone, unless it reconnected meanwhile (#217).
    private func sessionLost(_ client: SFTPTransport) async {
        guard transport === client else { return }
        transport = nil
        await client.close()
        if transport == nil { await onDisconnected?() }
    }

    public func disconnect() async {
        generation &+= 1
        let previous = transport
        transport = nil
        await previous?.close()
        if transport == nil { await onDisconnected?() }
    }

    /// Every entry, or an error naming the folder when a name had to be skipped.
    public func list(directory: String) async throws -> [SFTPRemoteEntry] {
        let path = try validatedRemotePath(directory)
        let (entries, skipped) = try await readDirectory(path)
        guard skipped == 0 else { throw RemoteListingError.incomplete(path, skipped) }
        return entries
    }

    /// What a panel shows: entries with a safe UTF-8 name, and how many others were skipped.
    /// Only the panel's own navigation passes `followingLink`: then a final link to a folder
    /// is listed as that folder (#190). Copy and delete planning never follow a link (#44).
    func listing(directory: String, followingLink: Bool = false) async throws -> RemoteListing {
        let path = try validatedRemotePath(directory)
        let (entries, skipped) = try await readDirectory(path, followingLink: followingLink)
        // Every skipped name was read and is unusable, so it never hides a valid name.
        return RemoteListing(entries: entries.map {
            RemoteEntry(name: $0.name, isDirectory: $0.isDirectory, size: $0.size.map { Int64(clamping: $0) },
                        modified: $0.modified, isRegularFile: $0.isRegularFile, isSymbolicLink: $0.isSymbolicLink)
        }, skippedCount: skipped)
    }

    private func readDirectory(_ path: String, followingLink: Bool = false) async throws -> ([SFTPRemoteEntry], Int) {
        try await perform { connection, operation in
            var metadata = RCSftpEntry()
            try SFTPConnectionError.check(followingLink ? rc_sftp_stat_target(connection, path, &metadata, operation)
                                                        : rc_sftp_stat(connection, path, &metadata, operation))
            guard metadata.has_mode != 0, metadata.mode & 0o170000 == 0o040000 else { throw SFTPConnectionError.remoteEntryIsNotARegularFile }
            var listing = RCSftpListing()
            defer { rc_sftp_listing_destroy(&listing) }
            try SFTPConnectionError.check(rc_sftp_list(connection, path, &listing, operation))
            var entries: [SFTPRemoteEntry] = []
            var skipped = 0
            for index in 0..<listing.count {
                let entry = listing.entries![index]
                let data = Data(bytes: entry.name!, count: entry.name_length)
                // One name that is not UTF-8 or not safe skips only its own entry.
                guard let name = String(data: data, encoding: .utf8), Self.isSafeSingleName(name),
                      (try? RemotePath.validateName(name)) != nil else {
                    skipped += 1
                    continue
                }
                let kind = entry.has_mode != 0 ? entry.mode & 0o170000 : 0
                entries.append(SFTPRemoteEntry(name: name, size: entry.has_size != 0 ? entry.size : nil,
                                               isDirectory: kind == 0o040000, isRegularFile: kind == 0o100000,
                                               modified: entry.has_modified != 0 ? Date(timeIntervalSince1970: Double(entry.modified)) : nil,
                                               isSymbolicLink: kind == 0o120000))
            }
            return (entries, skipped)
        }
    }

    /// The item itself (lstat): a link is reported as a link.
    func metadata(at remotePath: String) async throws -> RemoteEntry? {
        try await metadata(at: remotePath, followingLink: false)
    }

    /// What a link the user selected leads to (stat), or nil when its target is missing.
    func linkTarget(at remotePath: String) async throws -> RemoteEntry? {
        try await metadata(at: remotePath, followingLink: true)
    }

    private func metadata(at remotePath: String, followingLink: Bool) async throws -> RemoteEntry? {
        let path = try validatedRemotePath(remotePath)
        return try await perform { connection, operation in
            var entry = RCSftpEntry()
            let result = followingLink ? rc_sftp_stat_target(connection, path, &entry, operation)
                                       : rc_sftp_stat(connection, path, &entry, operation)
            if result == RC_SFTP_MISSING { return nil }
            try SFTPConnectionError.check(result)
            let kind = entry.has_mode != 0 ? entry.mode & 0o170000 : 0
            return RemoteEntry(name: RemotePath.name(path),
                isDirectory: kind == 0o040000, size: entry.has_size != 0 ? Int64(clamping: entry.size) : nil,
                modified: entry.has_modified != 0 ? Date(timeIntervalSince1970: Double(entry.modified)) : nil,
                isRegularFile: kind == 0o100000, isSymbolicLink: kind == 0o120000,
                permissions: entry.has_mode != 0 ? mode_t(entry.mode & 0o7777) : nil)
        }
    }

    /// Requests `permissions & 0o777`; the server's umask applies. A new folder
    /// without a local source requests 0o777, like OpenSSH `sftp mkdir`.
    public func createDirectory(at directory: String, named name: String, permissions: mode_t = 0o777) async throws {
        guard Self.isSafeSingleName(name) else { throw SFTPConnectionError.invalidRemoteName }
        let path = try validatedRemotePath(RemotePath.child(directory, name))
        try await perform { connection, operation in
            try SFTPConnectionError.check(rc_sftp_mkdir(connection, path, Int(permissions), operation))
        }
    }

    public func move(itemAt path: String, toDirectory directory: String, named name: String) async throws {
        guard Self.isSafeSingleName(name) else { throw SFTPConnectionError.invalidRemoteName }
        try await rename(path, to: RemotePath.child(directory, name), replace: false)
    }

    func rename(_ source: String, to destination: String, replace: Bool) async throws {
        let source = try validatedRemotePath(source), destination = try validatedRemotePath(destination)
        guard source != rootPath, destination != rootPath else { throw SFTPConnectionError.invalidRemotePath }
        try await perform { connection, operation in
            try SFTPConnectionError.check(rc_sftp_rename(connection, source, destination, replace ? 1 : 0, operation))
        }
    }

    public func deleteFile(at path: String) async throws { try await remove(path, directory: false) }

    func remove(_ path: String, directory: Bool) async throws {
        let path = try validatedRemotePath(path)
        guard path != rootPath else { throw SFTPConnectionError.invalidRemotePath }
        try await perform { connection, operation in
            try SFTPConnectionError.check(rc_sftp_remove(connection, path, directory ? 1 : 0, operation))
        }
    }

    public func download(remotePath: String, to destination: URL) async throws -> UInt64 {
        try await download(remotePath: remotePath, to: destination, quarantine: quarantine)
    }

    /// `followingLink` downloads the regular file that a selected link leads to (#190).
    func download(remotePath: String, to destination: URL, quarantine: FileQuarantineSource,
                  followingLink: Bool = false) async throws -> UInt64 {
        let path = try validatedRemotePath(remotePath)
        let client = try requireTransport()
        do {
            return try await SFTPDownloadWriter.receive(to: destination, quarantine: quarantine) { descriptor in
                do {
                    return try await client.perform(timeout: self.timeoutMilliseconds) { connection, operation in
                        var bytes: UInt64 = 0
                        let result = followingLink
                            ? rc_sftp_download_target(connection, path, descriptor, &bytes, operation)
                            : rc_sftp_download(connection, path, descriptor, &bytes, operation)
                        if result == RC_SFTP_LOCAL_WRITE {
                            throw FileManagerError.writeFailed(destination, rc_sftp_operation_local_error(operation))
                        }
                        try SFTPConnectionError.check(result)
                        return bytes
                    }
                } catch {
                    // `receive` may report a file that it could not remove instead of this error.
                    // A draining session is the transport's to keep or discard (#217).
                    if !(error is SFTPDrainingCancellation) { await self.closeIfUnusable(client, after: error) }
                    throw error
                }
            }
        } catch {
            if error is SFTPQueuedCancellation || error is SFTPDrainingCancellation { throw CancellationError() }
            // A cancellation from the transport closed the session above. Any other one
            // comes from Swift, after the bridge had returned: the session is in order.
            if !(error is CancellationError) { await closeIfUnusable(client, after: error) }
            throw error
        }
    }

    private func closeIfUnusable(_ client: SFTPTransport, after error: Error) async {
        guard !keepsSFTPSession(error), error is CancellationError || error is SFTPConnectionError else { return }
        let wasActive = transport === client
        if wasActive { transport = nil }
        await client.close()
        // As in `perform`: the panel shows at once that its session is gone, unless it reconnected meanwhile.
        if wasActive, transport == nil { await onDisconnected?() }
    }

    /// Returns false when the server refused the local modification time (#215).
    @discardableResult
    public func upload(localFile: URL, toDirectory directory: String) async throws -> Bool {
        guard Self.isSafeSingleName(localFile.lastPathComponent) else { throw SFTPConnectionError.invalidRemoteName }
        return try await upload(localFile: localFile, remotePath: RemotePath.child(directory, localFile.lastPathComponent))
    }

    /// Sets the local modification time on the open remote file. Returns false when the
    /// server refused it; the upload itself is complete (#215).
    /// `permissions`: requested instead of the local file's bits and set on the open file, so the
    /// server's umask does not apply (#219). A server that refuses them keeps the bits it chose.
    @discardableResult
    func upload(localFile: URL, remotePath: String, permissions: mode_t? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let path = try validatedRemotePath(remotePath)
        let source = Darwin.open(localFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(source) }
        return try await perform { connection, operation in
            var kept: Int32 = 0
            let result = if let permissions {
                rc_sftp_upload_mode(connection, path, source, Int(permissions & 0o777), &kept, operation)
            } else {
                rc_sftp_upload(connection, path, source, &kept, operation)
            }
            if result == RC_SFTP_LOCAL_READ {
                throw FileManagerError.readFailed(localFile, rc_sftp_operation_local_error(operation))
            }
            try SFTPConnectionError.check(result)
            return kept != 0
        }
    }

    private func perform<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer, OpaquePointer) throws -> T) async throws -> T {
        let client = try requireTransport()
        do { return try await client.perform(timeout: timeoutMilliseconds, body) }
        catch is SFTPQueuedCancellation { throw CancellationError() }
        catch is SFTPDrainingCancellation { throw CancellationError() }
        catch {
            if !keepsSFTPSession(error), transport === client {
                transport = nil
                await onDisconnected?()
            }
            throw error
        }
    }

    private func requireTransport() throws -> SFTPTransport {
        guard let transport else { throw SFTPConnectionError.notConnected }
        return transport
    }

    private func validatedRemotePath(_ path: String) throws -> String {
        let normalized = try Self.normalizedRemotePath(path)
        guard RemotePath.contains(normalized, root: rootPath) else { throw SFTPConnectionError.invalidRemotePath }
        return normalized
    }

    private static func normalizedRemotePath(_ path: String) throws -> String {
        guard RemotePath.isAbsolute(path), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !path.unicodeScalars.contains("\\") else {
            throw SFTPConnectionError.invalidRemotePath
        }
        let components = RemotePath.components(path)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else { throw SFTPConnectionError.invalidRemotePath }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    private static func isSafeSingleName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains("/")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

/// Publishes a complete staged download without overwriting anything.
enum SFTPDownloadWriter {
    static let chunkBytes: UInt32 = 64 * 1024

    static func receive(to destination: URL, quarantine: FileQuarantineSource, hook: FileOperationFault? = nil,
                        body: @escaping @Sendable (Int32) async throws -> UInt64) async throws -> UInt64 {
        try Task.checkCancellation()
        guard destination.isFileURL, destination.host == nil,
              destination.query == nil, destination.fragment == nil,
              !["", ".", "..", "/"].contains(destination.lastPathComponent) else {
            throw SFTPConnectionError.invalidDownloadDestination
        }
        let quarantine = try quarantine.make()
        let parent = destination.deletingLastPathComponent()
        let directoryFD = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directoryFD >= 0 else { throw Self.posixError() }
        defer { Darwin.close(directoryFD) }
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0 else { throw Self.posixError() }
        try quarantine.requireNoReservedNames(in: [destination.lastPathComponent], on: directoryFD)
        let temporaryName = ".RangeCommander-sftp-download-\(UUID().uuidString)"
        let descriptor = temporaryName.withCString {
            openat(directoryFD, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { throw Self.posixError() }
        defer { Darwin.close(descriptor) }
        do {
            let offset = try await publish(descriptor, named: temporaryName, in: directoryFD, directoryInfo,
                                           to: destination, quarantine: quarantine, hook: hook, body: body)
            // The download is complete and verified, whether or not its hidden file can be removed.
            _ = FileExchange.remove(temporaryName, in: directoryFD, ifSameAs: descriptor)
            return offset
        } catch {
            guard FileExchange.remove(temporaryName, in: directoryFD, ifSameAs: descriptor) else {
                throw FileExchange.leftBehind(parent.appendingPathComponent(temporaryName),
                                              after: error is SFTPQueuedCancellation || error is SFTPDrainingCancellation ? CancellationError() : error)
            }
            throw error
        }
    }

    private static func publish(
        _ descriptor: Int32, named temporaryName: String, in directoryFD: Int32, _ directoryInfo: stat,
        to destination: URL, quarantine: FileQuarantine, hook: FileOperationFault?,
        body: @escaping @Sendable (Int32) async throws -> UInt64
    ) async throws -> UInt64 {
        let offset = try await body(descriptor)
        try Task.checkCancellation()
        guard fsync(descriptor) == 0 else { throw Self.posixError() }
        var currentDirectory = stat()
        guard destination.deletingLastPathComponent().path.withCString({ fstatat(AT_FDCWD, $0, &currentDirectory, 0) }) == 0,
              currentDirectory.st_dev == directoryInfo.st_dev,
              currentDirectory.st_ino == directoryInfo.st_ino else {
            throw SFTPConnectionError.invalidDownloadDestination
        }
        // Cancellation after this commit point leaves the successful download intact.
        do {
            try await FileExchange.publishDownload(descriptor, named: temporaryName, in: directoryFD, to: destination,
                                                   quarantine: quarantine, hook: hook)
        } catch FileManagerError.destinationExists {
            throw SFTPConnectionError.destinationAlreadyExists
        }
        return offset
    }

    static func write(
        to destination: URL,
        quarantine: FileQuarantineSource,
        expectedSize: UInt64? = nil,
        hook: FileOperationFault? = nil,
        finishReading: @escaping @Sendable () async throws -> Void = {},
        readChunk: @escaping @Sendable (UInt64, UInt32) async throws -> Data
    ) async throws -> UInt64 {
        try await receive(to: destination, quarantine: quarantine, hook: hook) { descriptor in
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try await readChunk(offset, chunkBytes)
                try Task.checkCancellation()
                guard chunk.count <= Int(chunkBytes) else { throw SFTPConnectionError.invalidDownloadChunk }
                if chunk.isEmpty { break }
                guard offset <= UInt64.max - UInt64(chunk.count),
                      expectedSize.map({ offset + UInt64(chunk.count) <= $0 }) ?? true else {
                    throw SFTPConnectionError.downloadSizeChanged
                }
                try chunk.withUnsafeBytes { bytes in
                    var written = 0
                    while written < bytes.count {
                        try Task.checkCancellation()
                        let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { throw Self.posixError() }
                        written += count
                    }
                }
                offset += UInt64(chunk.count)
            }
            guard expectedSize.map({ $0 == offset }) ?? true else { throw SFTPConnectionError.downloadSizeChanged }
            try Task.checkCancellation()
            // A remote read/close error must leave no published local file.
            try await finishReading()
            try Task.checkCancellation()
            return offset
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
