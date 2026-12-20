import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// #220: sign-in through an SSH agent. Every agent is the test's own `/usr/bin/ssh-agent` on a
/// socket in a fresh `mkdtemp` folder, or a test socket that never answers. The owner's agent,
/// `SSH_AUTH_SOCK`, `~/.ssh`, the Keychain and saved connections are never used.
final class SFTPAgentTests: XCTestCase {
    func testAgentSignsInWithEd25519RSAAndECDSAKeys() async throws {
        for type in ["ed25519", "rsa", "ecdsa"] {
            let server = try serverFixture(keyType: type)
            let agent = try agentFixture()
            // A foreign identity first: the server refuses it and the next one signs in.
            let foreign = agent.directory.appendingPathComponent("foreign")
            try SFTPTestServer.generateKey(at: foreign)
            try agent.add(foreign)
            try agent.add(server.userKey)
            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          credential: .agent(socketPath: agent.socketPath),
                                          trustedHostKey: server.hostKey, rootPath: server.remote.path)
                let entries = try await service.list(directory: server.remote.path)
                XCTAssertTrue(entries.contains { $0.name == "seed.txt" }, "\(type): listing after agent sign-in")
            } catch {
                XCTFail("\(type): agent sign-in failed: \(error)")
            }
            await service.disconnect()
            agent.stop()
            server.stop()
        }
    }

    func testNoAgentEmptyAgentAndRejectedIdentitiesHaveClearErrors() async throws {
        let server = try serverFixture()
        let agent = try agentFixture()
        let longPath = agent.directory.appendingPathComponent(String(repeating: "a", count: 120)).path
        let cases: [(name: String, path: String?, expected: SFTPConnectionError)] = [
            ("no socket path", nil, .agentUnavailable),
            ("no socket at the path", agent.directory.appendingPathComponent("missing").path, .agentUnavailable),
            ("path longer than a Unix socket address", longPath, .agentUnavailable),
            ("agent without identities", agent.socketPath, .agentHasNoIdentities),
        ]
        for (name, path, expected) in cases {
            let error = await agentSignInError(server, socketPath: path)
            XCTAssertEqual(error, expected, name)
        }
        let foreign = agent.directory.appendingPathComponent("foreign")
        try SFTPTestServer.generateKey(at: foreign, type: "ecdsa")
        try agent.add(foreign)
        let rejected = await agentSignInError(server, socketPath: agent.socketPath)
        XCTAssertEqual(rejected, .agentIdentitiesRejected, "agent with only a foreign identity")
        let messages: [SFTPConnectionError] = [.agentUnavailable, .agentHasNoIdentities, .agentIdentitiesRejected]
        XCTAssertEqual(Set(messages.map(\.localizedDescription)).count, 3, "Three different agent messages")
        XCTAssertFalse(server.diagnostics.contains("Accepted publickey"))
    }

    /// The host key check comes first: with an untrusted key the agent is never contacted.
    func testAgentIsNotUsedWhenTheHostKeyIsNotTrusted() async throws {
        let server = try serverFixture()
        let agent = try agentFixture()
        try agent.add(server.userKey)
        let silent = try SilentAgentSocket()
        addTeardownBlock { silent.stop() }
        for path in [agent.socketPath, silent.path] {
            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          credential: .agent(socketPath: path), trustedHostKey: Self.syntheticHostKey(),
                                          rootPath: server.remote.path)
                XCTFail("An untrusted host key must stop the sign-in")
            } catch {
                XCTAssertEqual(error as? SFTPConnectionError, .hostKeyNotCaptured)
            }
            await service.disconnect()
        }
        XCTAssertEqual(silent.acceptedConnections, 0, "The agent must not be contacted before the host key check")
        XCTAssertFalse(server.diagnostics.contains("publickey"), "No public key may be offered to an untrusted host")
    }

    /// An agent that accepts the connection and never answers: the wait ends at the connect
    /// timeout or at once on cancellation, and the main thread keeps running meanwhile.
    @MainActor
    func testSilentAgentIsBoundedByTimeoutAndCancellationWithoutBlockingMainThread() async throws {
        let server = try serverFixture()
        let silent = try SilentAgentSocket()
        addTeardownBlock { silent.stop() }

        let timeout: Int64 = 1500
        let bounded = SFTPConnectionService(quarantine: .test, timeoutMilliseconds: timeout)
        let started = ContinuousClock.now
        let timed = Task.detached {
            try await bounded.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                      credential: .agent(socketPath: silent.path), trustedHostKey: server.hostKey)
        }
        // The main actor keeps running while the agent stays silent.
        while silent.acceptedConnections == 0, ContinuousClock.now - started < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(silent.acceptedConnections, 1, "The sign-in must reach the silent agent")
        let tickStart = ContinuousClock.now
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertLessThan(ContinuousClock.now - tickStart, .milliseconds(1000), "The main actor must not wait for the agent")
        do { try await timed.value; XCTFail("A silent agent must time out") }
        catch { XCTAssertEqual(error as? SFTPConnectionError, .timedOut) }
        let elapsed = ContinuousClock.now - started
        XCTAssertLessThan(elapsed, .milliseconds(timeout + 1500), "The wait ends at the connect timeout")
        await bounded.disconnect()

        let cancellable = SFTPConnectionService(quarantine: .test, timeoutMilliseconds: 30_000)
        let cancelled = Task.detached {
            try await cancellable.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          credential: .agent(socketPath: silent.path), trustedHostKey: server.hostKey)
        }
        let waitStart = ContinuousClock.now
        while silent.acceptedConnections < 2, ContinuousClock.now - waitStart < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(silent.acceptedConnections, 2, "The second sign-in must reach the silent agent")
        let cancelledAt = ContinuousClock.now
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("A cancelled agent sign-in must not connect") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(ContinuousClock.now - cancelledAt, .seconds(2), "Cancellation ends the agent wait promptly")
        let connected = await cancellable.isConnected
        XCTAssertFalse(connected)
        await cancellable.disconnect()
    }

    @MainActor
    func testAgentProfileStoresNothingSecretAndConnectsThroughInjectedSocket() async throws {
        let server = try serverFixture()
        let agent = try agentFixture()
        try agent.add(server.userKey)
        let secrets = InMemorySFTPSecrets()
        let defaults = try isolatedTestDefaults().defaults
        let manager = SFTPConnectionManagerModel(profilesStore: SFTPProfileStore(defaults: defaults), secrets: secrets)
        manager.serviceFactory = { SFTPConnectionService(quarantine: .test) }
        var socketPath: String? = nil
        manager.agentSocketPath = { socketPath }
        manager.draft.name = "Agent"; manager.draft.host = "127.0.0.1"; manager.draft.port = String(server.port)
        manager.draft.username = server.username; manager.draft.path = server.remote.path
        manager.draft.authenticationType = .agent
        XCTAssertTrue(manager.saveProfile())
        let id = try XCTUnwrap(manager.draft.id)
        for kind in ["password", "privateKey", "privateKeyPassphrase", "hostkey"] {
            XCTAssertNil(try secrets.read(kind, profileID: id), "An agent profile stores no \(kind)")
        }
        let stored = try XCTUnwrap(defaults.data(forKey: SFTPProfileStore.storageKey))
        let decoded = try JSONDecoder().decode([SFTPProfile].self, from: stored)
        XCTAssertEqual(decoded.first?.authenticationType, .agent)
        try secrets.write(String(openSSHPublicKey: server.hostKey), kind: "hostkey", profileID: id)

        // No agent: a clear error, after the host key check.
        manager.connect()
        try await awaitState(of: manager, description: "no agent") { !manager.isConnecting }
        XCTAssertEqual(manager.connectionErrorDetail, SFTPConnectionError.agentUnavailable.localizedDescription)

        socketPath = agent.socketPath
        var connected = false
        manager.onConnected = { _, _ in connected = true }
        manager.connect()
        try await awaitState(of: manager, description: "agent sign-in") { !manager.isConnecting }
        XCTAssertTrue(connected, manager.connectionErrorDetail ?? manager.statusMessage ?? "not connected")
        manager.cancel()
    }

    func testProfilesSavedBeforeTheAgentTypeDecodeUnchanged() throws {
        let id = UUID()
        let password = Data("{\"id\":\"\(id)\",\"name\":\"Old\",\"host\":\"example.test\",\"port\":22,\"path\":\"/\",\"username\":\"user\"}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(SFTPProfile.self, from: password),
                       SFTPProfile(id: id, name: "Old", host: "example.test", username: "user"))
        let key = Data("""
        {"id":"\(id)","name":"Key","host":"example.test","port":2222,"path":"/data","username":"user",\
        "authenticationType":"privateKey","privateKeyFileName":"id_ed25519"}
        """.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SFTPProfile.self, from: key),
                       SFTPProfile(id: id, name: "Key", host: "example.test", port: 2222, path: "/data", username: "user",
                                   authenticationType: .privateKey, privateKeyFileName: "id_ed25519"))
    }

    // MARK: - Fixtures

    private func serverFixture(keyType: String = "ed25519") throws -> SFTPTestServer {
        let server = try SFTPTestServer(passphrase: nil, keyType: keyType, cipher: nil)
        addTeardownBlock { server.stop() }
        return server
    }

    private func agentFixture() throws -> SSHAgentFixture {
        let agent = try SSHAgentFixture()
        addTeardownBlock { agent.stop() }
        return agent
    }

    private func agentSignInError(_ server: SFTPTestServer, socketPath: String?) async -> SFTPConnectionError? {
        let service = SFTPConnectionService(quarantine: .test)
        var result: SFTPConnectionError?
        do {
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                      credential: .agent(socketPath: socketPath), trustedHostKey: server.hostKey)
        } catch {
            result = error as? SFTPConnectionError
        }
        await service.disconnect()
        return result
    }

    private static func syntheticHostKey() throws -> SFTPHostKey {
        let bytes = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        return try SFTPHostKey(wireData: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + bytes)
    }
}

/// A short folder from `mkdtemp`: a Unix socket path must fit in 104 bytes.
private func shortTemporaryDirectory(_ prefix: String) throws -> URL {
    var template = Array("/private/tmp/\(prefix)-XXXXXX".utf8CString)
    guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return URL(fileURLWithPath: String(cString: made), isDirectory: true)
}

/// The test's own `ssh-agent`, a child process on a socket in a fresh folder. Keys are added
/// with `ssh-add`, whose environment alone names that socket.
private final class SSHAgentFixture: @unchecked Sendable {
    let directory: URL
    let socketPath: String
    private let process = Process()
    private let exited = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        directory = try shortTemporaryDirectory("rc-agent")
        socketPath = directory.appendingPathComponent("agent.sock").path
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        process.arguments = ["-D", "-a", socketPath]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        do { try process.run() } catch { try? FileManager.default.removeItem(at: directory); throw error }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: socketPath), Date() < deadline, process.isRunning { usleep(10_000) }
        guard FileManager.default.fileExists(atPath: socketPath) else {
            stop()
            throw NSError(domain: "SSHAgentFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "ssh-agent did not start"])
        }
    }

    func add(_ key: URL) throws {
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        add.arguments = ["-q", key.path]
        add.environment = ["PATH": "/usr/bin:/bin", "SSH_AUTH_SOCK": socketPath]
        add.standardInput = FileHandle.nullDevice; add.standardOutput = FileHandle.nullDevice; add.standardError = FileHandle.nullDevice
        try add.run()
        add.waitUntilExit()
        guard add.terminationStatus == 0 else { throw NSError(domain: "ssh-add", code: Int(add.terminationStatus)) }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if process.isRunning {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { stop() }
}

/// A Unix socket that accepts connections and never answers, like a hung agent.
private final class SilentAgentSocket: @unchecked Sendable {
    let directory: URL
    let path: String
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "sftp-silent-agent")
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var accepted: [Int32] = []
    private var stopped = false

    var acceptedConnections: Int { lock.lock(); defer { lock.unlock() }; return accepted.count }

    init() throws {
        directory = try shortTemporaryDirectory("rc-silent")
        path = directory.appendingPathComponent("agent.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { try? FileManager.default.removeItem(at: directory); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes.prefix(buffer.count - 1))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        descriptor = fd
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.resume()
    }

    private func acceptPending() {
        while true {
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            lock.lock(); accepted.append(client); lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let clients = accepted
        lock.unlock()
        source.cancel()
        queue.sync {}
        for client in clients { Darwin.close(client) }
        Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { stop() }
}
