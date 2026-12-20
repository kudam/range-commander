import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// #217: a cancelled SFTP download or upload keeps its session when the remote handle
/// closes cleanly. Only the disposable loopback sshd fixture is used.
final class SFTPCancellationTests: XCTestCase {
    func testCancelledDownloadKeepsTheSession() async throws {
        let server = try serverFixture()
        let source = try randomFile(named: "large.bin", bytes: 16 * 1024 * 1024, in: server.remote)
        let other = try randomFile(named: "other.bin", bytes: 300 * 1024 + 7, in: server.remote)
        let service = try await connect(server)
        let logins = try await server.settledLoginCount()

        let destination = server.local.appendingPathComponent("large.bin")
        let relay = CancellationRelay()
        let task = Task {
            try await NetworkTransferProgress.$current.withValue({ bytes in if bytes >= 4 * 1024 * 1024 { relay.fire() } }) {
                try await service.download(remotePath: source.path, to: destination)
            }
        }
        relay.install { task.cancel() }
        do { _ = try await task.value; XCTFail("The download must be cancelled") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let connected = await service.isConnected
        XCTAssertTrue(connected, "A cleanly cancelled download keeps its session")
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
        let copy = server.local.appendingPathComponent("other.bin")
        _ = try await service.download(remotePath: other.path, to: copy)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: copy)), SHA256.hash(data: try Data(contentsOf: other)))
        XCTAssertEqual(server.loginCount, logins, "No new login")
    }

    /// Before the first data, at 20 byte offsets and while the last requests wait for a stopped
    /// server: every cancellation returns at once and leaves the same session in order.
    func testDownloadCancelledAtTwentyTwoPointsKeepsTheSession() async throws {
        let server = try serverFixture()
        let size = 4 * 1024 * 1024 + 123
        let source = try randomFile(named: "large.bin", bytes: size, in: server.remote)
        let probe = try await SessionProbe(test: self, server: server)
        let points: [CancellationPoint] = [.beforeData] + Self.offsets(size).map { .afterBytes($0) } + [.waitingAfterLastData]
        XCTAssertGreaterThanOrEqual(points.count, 22)
        for (index, point) in points.enumerated() {
            let destination = server.local.appendingPathComponent("large-\(index).bin")
            try await cancel(at: point, size: size, server: server, label: "download \(point)") {
                try await probe.service.download(remotePath: source.path, to: destination)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "\(point)")
            try await probe.verifySession(after: "download \(point)")
        }
    }

    /// Before the first data, at 20 byte offsets, and while setting the time (#215) or closing:
    /// the partial file stays on the server as it is (#44), and the session stays in order.
    func testUploadCancelledAtTwentyThreePointsKeepsTheSession() async throws {
        let server = try serverFixture()
        let size = 4 * 1024 * 1024 + 321
        let source = try randomFile(named: "upload.bin", bytes: size, in: server.local)
        // SFTP v3 cannot carry this time, so this upload closes its handle right after the data.
        let timeless = try randomFile(named: "timeless.bin", bytes: size, in: server.local)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 7_258_118_400)], ofItemAtPath: timeless.path)
        let probe = try await SessionProbe(test: self, server: server)
        let points: [(CancellationPoint, URL)] = [(.beforeData, source)] + Self.offsets(size).map { (.afterBytes($0), source) }
            + [(.waitingAfterLastData, source), (.waitingAfterLastData, timeless)]
        XCTAssertGreaterThanOrEqual(points.count, 23)
        for (index, (point, local)) in points.enumerated() {
            let target = server.remote.appendingPathComponent("up-\(index).bin")
            let label = "upload \(point) \(local.lastPathComponent)"
            try await cancel(at: point, size: size, server: server, label: label) {
                try await probe.service.upload(localFile: local, remotePath: target.path)
            }
            try await probe.verifySession(after: label)
            // The bytes that reached the server are the start of the source, and nothing removed them.
            if case .afterBytes = point { XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), label) }
            if case .waitingAfterLastData = point { XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), label) }
            if FileManager.default.fileExists(atPath: target.path) {
                let sent = try Data(contentsOf: target)
                XCTAssertEqual(sent, try Data(contentsOf: local).prefix(sent.count), label)
            }
        }
    }

    /// A stopped server cannot answer the drain: the caller is cancelled at once, the session
    /// closes within the bound and reports it, and a new connection works.
    func testCancellationAgainstAStoppedServerClosesTheSessionWithinTheBound() async throws {
        for uploading in [false, true] {
            let server = try serverFixture()
            let size = 8 * 1024 * 1024
            let remote = try randomFile(named: "large.bin", bytes: size, in: server.remote)
            let local = try randomFile(named: "local.bin", bytes: size, in: server.local)
            let service = try await connect(server)
            let disconnected = DisconnectionRecorder()
            await service.setDisconnectionHandler { disconnected.record() }
            let relay = CancellationRelay()
            let task = Task {
                try await NetworkTransferProgress.$current.withValue({ bytes in
                    if bytes >= 256 * 1024 { relay.fire() }
                }) {
                    if uploading { _ = try await service.upload(localFile: local, remotePath: server.remote.appendingPathComponent("up.bin").path) }
                    else { _ = try await service.download(remotePath: remote.path, to: server.local.appendingPathComponent("down.bin")) }
                }
            }
            relay.install { server.pauseChildren(); task.cancel() }
            do { try await task.value; XCTFail("Must cancel") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            let cancelled = try XCTUnwrap(relay.firedAt)
            XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1), "The caller is cancelled at once")
            let deadline = ContinuousClock.now + .seconds(10)
            while disconnected.at == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            let at = try XCTUnwrap(disconnected.at, "The panel learns that the session is gone")
            XCTAssertGreaterThan(at - cancelled, .seconds(4), "The drain waits for its bound")
            XCTAssertLessThan(at - cancelled, .milliseconds(7_500), "and no longer")
            let connected = await service.isConnected
            XCTAssertFalse(connected)
            XCTAssertFalse(try localNames(server).contains { $0.hasPrefix(".RangeCommander") })
            server.resumeChildren()
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                credential: .privateKey(Data(contentsOf: server.userKey), passphrase: server.passphrase),
                trustedHostKey: server.hostKey, rootPath: server.remote.path)
            let entries = try await service.list(directory: server.remote.path)
            XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
            await service.disconnect()
        }
    }

    /// Disconnecting while a cancelled transfer drains ends the drain at once.
    func testDisconnectDuringADrainEndsItAtOnce() async throws {
        let server = try serverFixture()
        let remote = try randomFile(named: "large.bin", bytes: 8 * 1024 * 1024, in: server.remote)
        let service = try await connect(server)
        let relay = CancellationRelay()
        let task = Task {
            try await NetworkTransferProgress.$current.withValue({ bytes in if bytes >= 256 * 1024 { relay.fire() } }) {
                _ = try await service.download(remotePath: remote.path, to: server.local.appendingPathComponent("down.bin"))
            }
        }
        relay.install { server.pauseChildren(); task.cancel() }
        do { try await task.value; XCTFail("Must cancel") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        // The drain now waits for the stopped server.
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        await service.disconnect()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        let connected = await service.isConnected
        XCTAssertFalse(connected)
        server.resumeChildren()
    }

    // MARK: - Cancellation runner

    enum CancellationPoint: CustomStringConvertible {
        /// The server is stopped before the transfer starts.
        case beforeData
        /// The first progress report at or past this many bytes cancels.
        case afterBytes(Int)
        /// The last data arrived; the server stops, and then the transfer is cancelled.
        case waitingAfterLastData
        var description: String {
            switch self {
            case .beforeData: "before data"
            case .afterBytes(let bytes): "after \(bytes) bytes"
            case .waitingAfterLastData: "after the last data"
            }
        }
    }

    private static func offsets(_ size: Int) -> [Int] {
        let mib = 1024 * 1024
        return [1, 30_000, 65_536, 100_000, 131_072, 200_000, 262_144, 400_000, 524_288, 786_432,
                mib, mib * 3 / 2, 2 * mib, mib * 5 / 2, 3 * mib, mib * 7 / 2, size - 65_536, size - 30_000, size - 1, size]
    }

    /// Cancels `transfer` at `point`; the caller must be cancelled within a second.
    private func cancel(at point: CancellationPoint, size: Int, server: SFTPTestServer, label: String,
                        _ transfer: @escaping @Sendable () async throws -> Void) async throws {
        let relay = CancellationRelay()
        let paused = CancellationRelay()
        if case .beforeData = point { server.pauseChildren() }
        let task = Task {
            try await NetworkTransferProgress.$current.withValue({ bytes in
                switch point {
                case .afterBytes(let threshold): if bytes >= Int64(threshold) { relay.fire() }
                // On the connection's thread: its next request waits for the stopped server.
                case .waitingAfterLastData: if bytes == Int64(size) { paused.fire() }
                case .beforeData: break
                }
            }) { try await transfer() }
        }
        paused.install { server.pauseChildren() }
        relay.install { task.cancel() }
        switch point {
        case .afterBytes: break
        case .beforeData:
            try await Task.sleep(for: .milliseconds(300))
            relay.fire()
        case .waitingAfterLastData:
            let deadline = ContinuousClock.now + .seconds(10)
            while paused.firedAt == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(paused.firedAt, label)
            try await Task.sleep(for: .milliseconds(300))
            // The probe in `verifySession` sees a remote handle that is still open.
            let open = server.sessionProcesses().map { OpenFiles.count(of: $0, under: server.remote) }.reduce(0, +)
            XCTAssertGreaterThan(open, 0, "The server holds the transfer's file: \(label)")
            relay.fire()
        }
        do { try await task.value; XCTFail("Must cancel: \(label)") }
        catch { XCTAssertTrue(error is CancellationError, "\(label): \(error)") }
        let fired = try XCTUnwrap(relay.firedAt, label)
        XCTAssertLessThan(ContinuousClock.now - fired, .seconds(1), "Cancelled at once: \(label)")
        if case .afterBytes = point {} else { server.resumeChildren() }
        XCTAssertFalse(try localNames(server).contains { $0.hasPrefix(".RangeCommander") }, label)
    }

    // MARK: - Fixture

    private func serverFixture() throws -> SFTPTestServer {
        let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil)
        addTeardownBlock { server.stop() }
        return server
    }

    fileprivate func connect(_ server: SFTPTestServer) async throws -> SFTPConnectionService {
        let service = SFTPConnectionService(quarantine: .test)
        addTeardownBlock { await service.disconnect() }
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
            credential: .privateKey(Data(contentsOf: server.userKey), passphrase: server.passphrase),
            trustedHostKey: server.hostKey, rootPath: server.remote.path)
        return service
    }

    fileprivate func randomFile(named name: String, bytes: Int, in directory: URL) throws -> URL {
        var generator = SystemRandomNumberGenerator()
        var data = Data(count: (bytes + 7) / 8 * 8)
        data.withUnsafeMutableBytes { buffer in
            let words = buffer.bindMemory(to: UInt64.self)
            for index in words.indices { words[index] = generator.next() }
        }
        let url = directory.appendingPathComponent(name)
        try data.prefix(bytes).write(to: url)
        return url
    }

    private func localNames(_ server: SFTPTestServer) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: server.local.path)
    }
}

/// The session after a cancellation: same login, a listing, a verified download, and no
/// descriptor left open by the test process or by the server.
private struct SessionProbe {
    let service: SFTPConnectionService
    let server: SFTPTestServer
    let other: URL
    let logins: Int
    let descriptors: Int

    init(test: SFTPCancellationTests, server: SFTPTestServer) async throws {
        self.server = server
        other = try test.randomFile(named: "other.bin", bytes: 300 * 1024 + 7, in: server.remote)
        service = try await test.connect(server)
        logins = try await server.settledLoginCount()
        // A first verified download opens whatever the process keeps open afterwards.
        let copy = server.local.appendingPathComponent("warm-up.bin")
        _ = try await service.download(remotePath: other.path, to: copy)
        try FileManager.default.removeItem(at: copy)
        descriptors = OpenFiles.count(of: getpid())
    }

    func verifySession(after label: String) async throws {
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "other.bin" }, label)
        let connected = await service.isConnected
        XCTAssertTrue(connected, label)
        let copy = server.local.appendingPathComponent("other-copy.bin")
        _ = try await service.download(remotePath: other.path, to: copy)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: copy)), SHA256.hash(data: try Data(contentsOf: other)), label)
        try FileManager.default.removeItem(at: copy)
        XCTAssertEqual(server.loginCount, logins, "No new login: \(label)")
        XCTAssertEqual(OpenFiles.count(of: getpid(), under: server.local) + OpenFiles.count(of: getpid(), under: server.remote), 0,
                       "Test process: \(label)")
        let deadline = ContinuousClock.now + .seconds(2)
        while OpenFiles.count(of: getpid()) != descriptors, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(OpenFiles.count(of: getpid()), descriptors, "Test process descriptors: \(label)")
        let pids = server.sessionProcesses()
        XCTAssertFalse(pids.isEmpty, label)
        XCTAssertEqual(pids.map { OpenFiles.count(of: $0, under: server.remote) }.reduce(0, +), 0, "Server: \(label)")
    }
}

enum OpenFiles {
    static func descriptors(of pid: pid_t) -> [proc_fdinfo] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 32)
        let used = list.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return used > 0 ? Array(list.prefix(Int(used) / stride)) : []
    }

    static func count(of pid: pid_t) -> Int { descriptors(of: pid).count }
    /// Open files of `pid` inside `directory`.
    static func count(of pid: pid_t, under directory: URL) -> Int {
        // Foundation's `resolvingSymlinksInPath` drops "/private"; the kernel reports it.
        guard let real = realpath(directory.path, nil) else { return 0 }
        defer { free(real) }
        let prefix = String(cString: real) + "/"
        return descriptors(of: pid).filter { descriptor in
            guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return false }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return false }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            return path.hasPrefix(prefix)
        }.count
    }
}

/// Runs its action once, from whichever thread asks first; an early request waits for the action.
private final class CancellationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var fired: ContinuousClock.Instant?
    var firedAt: ContinuousClock.Instant? { lock.lock(); defer { lock.unlock() }; return fired }
    func install(_ action: @escaping () -> Void) {
        lock.lock(); self.action = action; let requested = fired != nil; lock.unlock()
        if requested { action() }
    }
    func fire() {
        lock.lock(); let first = fired == nil; if first { fired = .now }; let action = action; lock.unlock()
        if first { action?() }
    }
}

private final class DisconnectionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var first: ContinuousClock.Instant?
    var at: ContinuousClock.Instant? { lock.lock(); defer { lock.unlock() }; return first }
    func record() { lock.lock(); if first == nil { first = .now }; lock.unlock() }
}

extension SFTPTestServer {
    /// Successful logins recorded by the disposable daemon.
    var loginCount: Int { diagnostics.components(separatedBy: "Accepted ").count - 1 }

    /// The log reaches its file asynchronously: wait until the first login is recorded.
    func settledLoginCount() async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(3)
        while loginCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(loginCount, 0, "The fixture logs its logins")
        return loginCount
    }

    /// The daemon's session processes, which serve SFTP (`internal-sftp`).
    func sessionProcesses() -> [pid_t] {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("sshd.pid"), encoding: .utf8),
              let root = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
        var known: Set<pid_t> = [root], frontier = [root]
        while let parent = frontier.popLast() {
            let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), nil, 0)
            guard bytes > 0 else { continue }
            var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.size + 16)
            let used = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), $0.baseAddress, Int32($0.count)) }
            for pid in pids.prefix(Int(max(used, 0)) / MemoryLayout<pid_t>.size) where pid > 0 && known.insert(pid).inserted {
                frontier.append(pid)
            }
        }
        known.remove(root)
        return Array(known)
    }
}
