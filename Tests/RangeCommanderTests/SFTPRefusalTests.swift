import Darwin
import Foundation
import os
import XCTest
@testable import RangeCommander

final class SFTPRefusalTests: XCTestCase {
    private func fixture(virtual: Bool = false, rename: Bool = false) throws -> SFTPTestServer {
        var command: String?
        if virtual {
            #if SWIFT_PACKAGE
            let bundle = Bundle.module
            #else
            let bundle = Bundle(for: SFTPRefusalTests.self)
            #endif
            let script = try XCTUnwrap(bundle.resourceURL).appendingPathComponent("SFTP/refusals.py")
            command = "/usr/bin/python3 -I -B '\(script.path)'" + (rename ? " rename" : "")
        }
        let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil, subsystem: command)
        addTeardownBlock { server.stop() }
        return server
    }

    private func connect(_ server: SFTPTestServer) async throws -> SFTPConnectionService {
        let service = SFTPConnectionService(quarantine: .test, timeoutMilliseconds: 2000)
        addTeardownBlock { await service.disconnect() }
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                  password: "range-commander-synthetic-password", trustedHostKey: server.hostKey)
        return service
    }

    private func expect(_ expected: SFTPConnectionError, _ key: String?, on service: SFTPConnectionService,
                        root: String = "/", line: UInt = #line, action: () async throws -> Void) async throws {
        if key != nil { await service.setDisconnectionHandler { XCTFail("Session lost", line: line) } }
        do { try await action(); XCTFail("Expected \(expected)", line: line) }
        catch {
            XCTAssertEqual(error as? SFTPConnectionError, expected, line: line)
            if let key { XCTAssertEqual(error.localizedDescription, L10n.string("sftp.error." + key), line: line) }
        }
        let connected = await service.isConnected
        XCTAssertEqual(connected, key != nil, line: line)
        if key != nil {
            if connected {
                let entries = try await service.list(directory: root)
                if root != "/" { XCTAssertTrue(entries.contains { $0.name == "seed.txt" }, line: line) }
            }
            await service.setDisconnectionHandler {}
        }
    }

    func testOpenSSHRefusals() async throws {
        let server = try fixture()
        let root = server.remote.path
        let folder = server.remote.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("file")
        let data = Data("original".utf8)
        try data.write(to: file)
        let source = server.local.appendingPathComponent("new")
        try data.write(to: source)
        XCTAssertEqual(chmod(folder.path, 0), 0)
        defer { XCTAssertEqual(chmod(folder.path, 0o755), 0) }
        let operations: [(SFTPConnectionService) async throws -> Void] = [
            { _ = try await $0.list(directory: folder.path) },
            { try await $0.createDirectory(at: folder.path, named: "new") },
            { try await $0.move(itemAt: file.path, toDirectory: folder.path, named: "renamed") },
            { try await $0.deleteFile(at: file.path) },
            { try await $0.upload(localFile: source, toDirectory: folder.path) }
        ]
        for operation in operations {
            let service = try await connect(server)
            try await expect(.permissionDenied, "permissionDenied", on: service, root: root) { try await operation(service) }
            await service.disconnect()
        }
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["file"])
        let seed = server.remote.appendingPathComponent("seed.txt")
        let original = try Data(contentsOf: seed)
        let mkdir = try await connect(server)
        try await expect(.destinationAlreadyExists, "collision", on: mkdir, root: root) {
            try await mkdir.createDirectory(at: root, named: "locked")
        }
        let rename = try await connect(server)
        try await expect(.destinationAlreadyExists, "collision", on: rename, root: root) {
            try await rename.move(itemAt: file.path, toDirectory: root, named: "seed.txt")
        }
        XCTAssertEqual(try Data(contentsOf: seed), original)
        XCTAssertEqual(try Data(contentsOf: file), data)
        let long = try await connect(server)
        try await expect(.refused, "refused", on: long, root: root) {
            try await long.createDirectory(at: root, named: String(repeating: "a", count: 300))
        }
    }

    func testLocalWriteFailure() async throws {
        let server = try fixture()
        let service = try await connect(server)
        let source = server.remote.appendingPathComponent("large")
        try Data(count: 4 << 20).write(to: source)
        let destination = server.local.appendingPathComponent("copy")
        await service.setDisconnectionHandler { XCTFail("Session lost") }
        do {
            _ = try await NetworkTransferProgress.$current.withValue({ bytes in
                if bytes > 0 { Self.breakStage(in: server.local) }
            }) {
                try await service.download(remotePath: source.path, to: destination)
            }
            XCTFail("Expected EBADF")
        } catch FileManagerError.writeFailed(let path, let code) {
            XCTAssertEqual(path, destination)
            XCTAssertEqual(code, EBADF)
            XCTAssertEqual(FileManagerError.writeFailed(path, code).localizedDescription,
                           FileManagerError.writeFailed(destination, EBADF).localizedDescription)
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.local.path), [])
        let connected = await service.isConnected
        XCTAssertTrue(connected)
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
        await service.setDisconnectionHandler {}
    }

    /// Makes the running download's own stage descriptor read-only, so its next write fails with EBADF.
    private static func breakStage(in folder: URL) {
        guard let root = realpath(folder.path, nil) else { return XCTFail("No folder") }
        defer { free(root) }
        let prefix = String(cString: root) + "/"
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for fd in 3..<getdtablesize() where fcntl(fd, F_GETPATH, &buffer) == 0 {
            let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            guard path.hasPrefix(prefix),
                  URL(fileURLWithPath: path).lastPathComponent.hasPrefix(".RangeCommander-sftp-download-") else { continue }
            let readOnly = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard readOnly >= 0 else { return XCTFail("Cannot open stage") }
            defer { close(readOnly) }
            XCTAssertEqual(dup2(readOnly, fd), fd)
            return
        }
        XCTFail("No stage descriptor")
    }

    /// A panel download goes through a hidden folder; the message names the file the user asked for.
    func testLocalWriteFailureOfAPanelDownloadNamesTheFinalFile() async throws {
        let server = try fixture()
        let service = try await connect(server)
        let source = server.remote.appendingPathComponent("large")
        try Data(count: 4 << 20).write(to: source)
        let local = server.local
        let transfer = SFTPTransferService(service: service)
        let request = RemoteCopyRequest(service: transfer, uploading: false, paths: [source], target: local,
            location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1"),
            localIdentities: [try FileObjectIdentity.capture(at: local)], sourceTabID: UUID(), destinationTabID: UUID())
        let broken = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await RemoteTransferEngine(service: transfer).copy(
                request, runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()),
                progress: { value in
                    guard (value.completedBytes ?? 0) > 0, !broken.withLock({ let was = $0; $0 = true; return was }) else { return }
                    Self.breakStage(in: local)
                }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
            XCTFail("Expected EBADF")
        } catch FileManagerError.writeFailed(let path, let code) {
            XCTAssertEqual(path, local.appendingPathComponent("large"))
            XCTAssertEqual(code, EBADF)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: local.path), [])
        let connected = await service.isConnected
        XCTAssertTrue(connected)
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
    }

    func testVirtualStatuses() async throws {
        let server = try fixture(virtual: true)
        let cases: [(String, SFTPConnectionError, String?)] = [
            ("8", .operationUnsupported, "operationUnsupported"), ("14", .serverNoSpace, "serverNoSpace"),
            ("15", .quotaExceeded, "quotaExceeded"), ("11", .destinationAlreadyExists, "collision"),
            ("4", .refused, "refused"), ("6", .transportFailed, nil), ("7", .transportFailed, nil),
            ("short", .transportFailed, nil)
        ]
        for (name, error, key) in cases {
            let service = try await connect(server)
            try await expect(error, key, on: service) { try await service.createDirectory(at: "/", named: name) }
            await service.disconnect()
        }
        let service = try await connect(server)
        try await expect(.operationUnsupported, "operationUnsupported", on: service) {
            try await service.rename("/source", to: "/target", replace: true)
        }
    }

    func testMalformedReplacingRenameAfterRefusal() async throws {
        let service = try await connect(fixture(virtual: true, rename: true))
        do { try await service.createDirectory(at: "/", named: "8"); XCTFail() }
        catch { XCTAssertEqual(error as? SFTPConnectionError, .operationUnsupported) }
        try await expect(.transportFailed, nil, on: service) {
            try await service.rename("/source", to: "/target", replace: true)
        }
    }

    func testVirtualTransferRefusals() async throws {
        let server = try fixture(virtual: true)
        let source = server.local.appendingPathComponent("upload")
        try Data(count: 4 << 20).write(to: source)
        let cases: [(String, SFTPConnectionError, String?)] = [
            ("15", .quotaExceeded, "quotaExceeded"), ("14", .serverNoSpace, "serverNoSpace"),
            ("15-reject", .incompleteRemoteUpload, nil), ("15-silent", .incompleteRemoteUpload, nil)
        ]
        for (name, error, key) in cases {
            let service = try await connect(server)
            try await expect(error, key, on: service) { try await service.upload(localFile: source, remotePath: "/" + name) }
            await service.disconnect()
        }
        let service = try await connect(server)
        try await expect(.permissionDenied, "permissionDenied", on: service) {
            _ = try await service.download(remotePath: "/3", to: server.local.appendingPathComponent("copy"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: server.local.path), ["upload"])
    }

    func testListingTimeout() async throws {
        let server = try fixture()
        let service = try await connect(server)
        server.pauseChildren()
        defer { server.resumeChildren() }
        try await expect(.timedOut, nil, on: service) { _ = try await service.list(directory: server.remote.path) }
    }
}
