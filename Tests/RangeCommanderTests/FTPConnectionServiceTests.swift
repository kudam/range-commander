import Foundation
import Darwin
import LibCurlBridge
import XCTest
@testable import RangeCommander

final class FTPConnectionServiceTests: XCTestCase {
    func testTransportFailuresProvideActionableMessages() {
        for code: Int32 in [7, 18, 28, 52, 55, 56] {
            XCTAssertEqual(FTPConnectionError.transportFailed(code).localizedDescription, L10n.string("ftp.error.interrupted"))
        }
        XCTAssertEqual(FTPConnectionError.transportFailed(60).localizedDescription, L10n.string("ftp.error.certificate"))
        XCTAssertEqual(FTPConnectionError.transportFailed(99).localizedDescription, L10n.string("ftp.error.transport", Int32(99)))
    }

    func testFTPServerLifecycleBoundsUnresponsiveChildren() throws {
        let silent = try FTPTestServer(payload: Data(), fixtureCode: "import time; time.sleep(60)", deadline: 0.3)
        let silentPID: Int32
        do {
            try silent.start()
            XCTFail("A silent server must time out")
            return
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("readiness"))
            silentPID = silent.childPID
        }
        XCTAssertEqual(kill(silentPID, 0), -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: silent.fixturePath))

        let stubborn = try FTPTestServer(payload: Data(), fixtureCode: "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print('READY 12345', flush=True); time.sleep(60)", deadline: 0.3)
        try stubborn.start()
        let pid = stubborn.childPID
        XCTAssertFalse(stubborn.stop(reportTimeout: false))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubborn.fixturePath))
    }

    func testBundledLibcurlAdvertisesFTPAndTLS() {
        XCTAssertEqual(LibcurlFTPTransportBackend.runtimeVersion, "8.22.0")
        XCTAssertTrue(LibcurlFTPTransportBackend.supports(false))
        XCTAssertTrue(LibcurlFTPTransportBackend.supports(true))
    }

    func testRemoteLocationUsesExplicitFTPSDefaultPortAndOmitsCredentials() throws {
        let ftp = try RemoteLocation(scheme: .ftp, host: "example.test")
        let ftps = try RemoteLocation(scheme: .ftps, host: "secure.test", path: "pub/files")

        XCTAssertEqual(ftp.port, 21)
        XCTAssertEqual(ftps.port, 21)
        XCTAssertEqual(ftps.path, "/pub/files")
        XCTAssertEqual(ftps.url?.absoluteString, "ftps://secure.test:21/pub/files")
        XCTAssertFalse(ftp.url?.absoluteString.contains("@") == true)
    }

    func testRemotePathsPreserveWhitespaceAndEncodeItForTransfers() throws {
        for scheme in RemoteProtocol.allCases {
            let location = try RemoteLocation(scheme: scheme, host: "example.test", path: " docs ")
            XCTAssertEqual(location.path, "/ docs ")
            XCTAssertTrue(try XCTUnwrap(location.url).absoluteString.hasSuffix("/%20docs%20"))
            XCTAssertEqual(try RemoteURL(location: location, path: " docs / ").path, "/ docs / ")
            XCTAssertEqual(try RemoteURL(location: location, path: "").path, "/")
        }
    }

    func testInvalidHostAndPortAreRejected() {
        XCTAssertThrowsError(try RemoteLocation(scheme: .ftp, host: "user@example.test"))
        XCTAssertThrowsError(try RemoteLocation(scheme: .ftp, host: "example.test", port: 0))
    }

    func testPlainFTPRequiresConfirmationAndInjectedBackendReceivesFTPS() async throws {
        let backend = RecordingFTPBackend()
        let service = FTPConnectionService(backend: backend)
        let plain = try RemoteLocation(scheme: .ftp, host: "plain.test")
        let secure = try RemoteLocation(scheme: .ftps, host: "secure.test")

        do {
            _ = try await service.connect(to: plain, credentials: SessionCredentials(username: "user", password: "secret"))
            XCTFail("Plain FTP must require explicit user confirmation.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .plainFTPRequiresConfirmation)
        }

        let session = try await service.connect(to: secure, credentials: SessionCredentials(username: "user", password: "secret"))
        XCTAssertEqual(session.location, secure)
        XCTAssertTrue(backend.options?.passiveMode == true)
        XCTAssertEqual(backend.options?.timeout, .seconds(30))
    }

    func testLibcurlOutputSinkRejectsChunkBeyondLimitWithoutWritingPastLimit() throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-libcurl-cap-\(UUID().uuidString)")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: NSNumber(value: 0o600)]))
        var descriptor = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer {
            if descriptor >= 0 { _ = Darwin.close(descriptor) }
            try? FileManager.default.removeItem(at: url)
        }

        var bytesWritten: UInt64 = 0
        let first = Data("abc".utf8).withUnsafeBytes { rc_ftp_output_write(descriptor, $0.baseAddress, $0.count, 4, &bytesWritten) }
        let final = Data("d".utf8).withUnsafeBytes { rc_ftp_output_write(descriptor, $0.baseAddress, $0.count, 4, &bytesWritten) }
        let overflow = Data("ef".utf8).withUnsafeBytes { rc_ftp_output_write(descriptor, $0.baseAddress, $0.count, 4, &bytesWritten) }

        XCTAssertEqual(first, 1)
        XCTAssertEqual(final, 1)
        XCTAssertEqual(overflow, 0)
        XCTAssertEqual(bytesWritten, 4)
        XCTAssertEqual(try Data(contentsOf: url), Data("abcd".utf8))
        XCTAssertEqual(Darwin.close(descriptor), 0)
        descriptor = -1
    }

    func testLibcurlCancellationProgressIgnoresNilPointer() {
        rc_ftp_cancellation_progress(nil, nil, nil)
        let cancellation = rc_ftp_cancellation_create()
        XCTAssertNotNil(cancellation)
        rc_ftp_cancellation_progress(cancellation, { _, _ in }, nil)
        rc_ftp_cancellation_destroy(cancellation)
    }

    func testMLSDListingParsesNamesWithSpacesAndRejectsSpecialEntries() throws {
        let listing = Data([
            "type=cdir; .",
            "type=pdir; ..",
            "type=dir;modify=20260927120000; folder name",
            "size=7;type=file;modify=20260927120000; payload file.txt",
            "type=os.unix=slink;link=target; shortcut",
            "type=OS.unix=FIFO; pipe"
        ].joined(separator: "\r\n").utf8)

        let entries = try FTPDirectoryListingParser.parse(listing)
        XCTAssertEqual(entries.map(\.name), ["folder name", "payload file.txt", "pipe", "shortcut"])
        XCTAssertEqual(entries[0].isDirectory, true)
        XCTAssertEqual(entries[1].size, 7)
        XCTAssertFalse(entries[2].isRegularFile)
        XCTAssertFalse(entries[3].isRegularFile)
    }

    /// #190: MLSD link types, in any case and with an optional target, are links; other types are not.
    func testMLSDAndLISTMarkSymbolicLinks() throws {
        let machine = try FTPDirectoryListingParser.listing(Data([
            "type=OS.unix=slink; one",
            "type=os.unix=symlink:/var/www/site; two",
            "type=OS.UNIX=SLINK:target; three",
            "type=OS.unix=FIFO; pipe",
            "type=file;size=1; file",
        ].joined(separator: "\r\n").utf8), format: .machine).entries
        XCTAssertEqual(machine.filter(\.isSymbolicLink).map(\.name).sorted(), ["one", "three", "two"])
        XCTAssertTrue(machine.allSatisfy { !$0.isSymbolicLink || (!$0.isDirectory && !$0.isRegularFile) })
        let list = try FTPDirectoryListingParser.listing(Data([
            "lrwxrwxrwx   1 user     group            16 Dec  3 10:00 www -> /var/www/site",
            "-rw-r--r--   1 user     group             1 Dec  3 10:00 file",
        ].joined(separator: "\r\n").utf8), format: .unix).entries
        XCTAssertEqual(list.filter(\.isSymbolicLink).map(\.name), ["www"])
    }

    func testBundledLibcurlExplicitFTPSListsAndDownloadsThroughPassiveMLSD() async throws {
        let payload = Data("fixture payload over protected FTP data channel".utf8)
        let server = try FTPTestServer(payload: payload)
        defer { server.stop() }
        try server.start()

        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }

        let entries: [RemoteEntry]
        do {
            entries = try await service.list(try RemoteURL(location: location), session: session)
        } catch {
            XCTFail("FTPS listing failed: \(error); \(server.readDiagnostics())")
            throw error
        }
        XCTAssertEqual(entries.map(\.name), ["folder name", "payload file.txt"])
        let destinationDirectory = try temporaryDirectory()
        let destination = destinationDirectory.appendingPathComponent("download.txt")
        let result = try await service.download(
            try RemoteURL(location: location, path: "/payload file.txt"),
            session: session,
            to: destination
        )
        XCTAssertEqual(result.byteCount, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: destination), payload)

        let root = try RemoteURL(location: location)
        try await service.createDirectory(at: root, named: "new folder", session: session)
        let afterCreate = try await service.list(root, session: session)
        XCTAssertTrue(afterCreate.contains { $0.name == "new folder" && $0.isDirectory })
        do {
            try await service.createDirectory(at: root, named: "new folder", session: session)
            XCTFail("MKD must not accept a duplicate directory name.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .remoteNameCollision("new folder"))
        }

        let remoteFile = try RemoteURL(location: location, path: "/payload file.txt")
        try await service.deleteFile(remoteFile, session: session)
        let afterDelete = try await service.list(root, session: session)
        XCTAssertFalse(afterDelete.contains { $0.name == "payload file.txt" })
        do {
            try await service.deleteFile(try RemoteURL(location: location, path: "/folder name"), session: session)
            XCTFail("DELE must never recursively remove a directory.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .remoteFileOnly)
        }
    }

    func testBundledLibcurlUploadsSpacedFileWithoutChangingBytes() async throws {
        let payload = Data([0x00, 0x01, 0x7f, 0x80, 0xfe, 0xff]) + Data((0..<4096).map { UInt8($0 % 251) })
        let server = try FTPTestServer(payload: Data("existing".utf8))
        defer { server.stop() }
        try server.start()
        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let sourceDirectory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let source = sourceDirectory.appendingPathComponent("upload with spaces.bin")
        try payload.write(to: source)
        let root = try RemoteURL(location: location)

        try await service.upload(localFile: source, toDirectory: root, session: session)
        let listing = try await service.list(root, session: session)
        XCTAssertTrue(listing.contains { $0.name == source.lastPathComponent && !$0.isDirectory })
        let downloaded = sourceDirectory.appendingPathComponent("round-trip.bin")
        _ = try await service.download(try RemoteURL(location: location, path: "/upload with spaces.bin"), session: session, to: downloaded)
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
    }

    func testUploadCollisionDoesNotChangeRemoteUntilExplicitReplacement() async throws {
        let oldPayload = Data("original remote bytes".utf8)
        let newPayload = Data([0x00, 0x20, 0x80, 0xff, 0x0a])
        let server = try FTPTestServer(payload: oldPayload)
        defer { server.stop() }
        try server.start()
        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let sourceDirectory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDirectory) }
        let source = sourceDirectory.appendingPathComponent("payload file.txt")
        try newPayload.write(to: source)
        let root = try RemoteURL(location: location)
        let remote = try RemoteURL(location: location, path: "/payload file.txt")

        do {
            try await service.upload(localFile: source, toDirectory: root, session: session)
            XCTFail("Existing destinations require explicit replacement confirmation.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .remoteNameCollision("payload file.txt"))
        }
        let beforeConfirmation = sourceDirectory.appendingPathComponent("before-confirmation.txt")
        _ = try await service.download(remote, session: session, to: beforeConfirmation)
        XCTAssertEqual(try Data(contentsOf: beforeConfirmation), oldPayload)

        try await service.upload(localFile: source, toDirectory: root, session: session, replacingExisting: true)
        let afterConfirmation = sourceDirectory.appendingPathComponent("after-confirmation.txt")
        _ = try await service.download(remote, session: session, to: afterConfirmation)
        XCTAssertEqual(try Data(contentsOf: afterConfirmation), newPayload)
    }

    func testFTPCommandsPreserveSpacesAndRejectLineBreakInjection() async throws {
        let server = try FTPTestServer(payload: Data("payload".utf8))
        defer { server.stop() }
        try server.start()

        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let root = try RemoteURL(location: location)

        try await service.createDirectory(at: root, named: "folder with spaces", session: session)
        for name in ["new\r\nDELE /payload file.txt", "new\nDELE /payload file.txt", "new\u{0085}DELE /payload file.txt"] {
            do {
                try await service.createDirectory(at: root, named: name, session: session)
                XCTFail("FTP control characters must not be accepted in a command path.")
            } catch let error as RemoteURLError {
                XCTAssertEqual(error, .unsafeName(name))
            }
        }

        let afterRejectedCommands = try await service.list(root, session: session)
        XCTAssertTrue(afterRejectedCommands.contains { $0.name == "payload file.txt" })
        let spacedFile = try RemoteURL(location: location, path: "/payload file.txt")
        try await service.deleteFile(spacedFile, session: session)
        let afterDelete = try await service.list(root, session: session)
        XCTAssertFalse(afterDelete.contains { $0.name == "payload file.txt" })

        for path in ["/payload file.txt\r\nDELE /victim", "/payload file.txt\nDELE /victim"] {
            do {
                try await service.deleteFile(try RemoteURL(location: location, path: path), session: session)
                XCTFail("FTP control characters must not be accepted in a command path.")
            } catch let error as RemoteURLError {
                XCTAssertEqual(error, .unsafeName(String(path.split(separator: "/")[0])))
            }
        }
    }

    func testLoginDirectoryDoesNotRedirectListingOrDownload() async throws {
        let (server, service, session) = try await startLoginDirectoryServer()
        defer { server.stop() }
        defer { Task { await service.disconnect(session) } }
        let location = session.location

        let rootNames = try await service.list(try RemoteURL(location: location), session: session).map(\.name)
        XCTAssertEqual(rootNames.sorted(), ["docs", "folder name", "home", "payload file.txt", "var"])
        let docs = try await service.list(try RemoteURL(location: location, path: "/docs"), session: session)
        XCTAssertEqual(docs.first { $0.name == "same name.txt" }?.size, Int64("absolute same".utf8.count))
        let destination = try temporaryDirectory().appendingPathComponent("download.txt")
        _ = try await service.download(try RemoteURL(location: location, path: "/docs/same name.txt"), session: session, to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "absolute same")
    }

    func testLoginDirectoryDoesNotRedirectMutations() async throws {
        let (server, service, session) = try await startLoginDirectoryServer()
        defer { server.stop() }
        defer { Task { await service.disconnect(session) } }
        let location = session.location
        let docs = try RemoteURL(location: location, path: "/docs")
        let absolute = server.remote.appendingPathComponent("docs")
        let login = server.remote.appendingPathComponent("home/user/docs")
        let fileManager = FileManager.default
        let payload = Data([0x00, 0x7f, 0x80, 0xff]) + Data("uploaded bytes".utf8)
        let source = try temporaryDirectory().appendingPathComponent("upload with spaces.bin")
        try payload.write(to: source)

        await attempt("upload") { try await service.upload(localFile: source, toDirectory: docs, session: session) }
        XCTAssertEqual(try? Data(contentsOf: absolute.appendingPathComponent("upload with spaces.bin")), payload)
        XCTAssertFalse(fileManager.fileExists(atPath: login.appendingPathComponent("upload with spaces.bin").path))
        XCTAssertEqual(try stagedUploads(in: server.remote), [])

        await attempt("create directory") { try await service.createDirectory(at: docs, named: "new folder", session: session) }
        var isDirectory: ObjCBool = false
        XCTAssertTrue(fileManager.fileExists(atPath: absolute.appendingPathComponent("new folder").path, isDirectory: &isDirectory) && isDirectory.boolValue)
        XCTAssertFalse(fileManager.fileExists(atPath: login.appendingPathComponent("new folder").path))

        await attempt("rename") {
            try await service.rename(try RemoteURL(location: location, path: "/docs/old name.txt"),
                                     to: try RemoteURL(location: location, path: "/docs/new name.txt"), session: session)
        }
        XCTAssertEqual(try? String(contentsOf: absolute.appendingPathComponent("new name.txt"), encoding: .utf8), "absolute old")
        XCTAssertFalse(fileManager.fileExists(atPath: absolute.appendingPathComponent("old name.txt").path))
        XCTAssertEqual(try? String(contentsOf: login.appendingPathComponent("old name.txt"), encoding: .utf8), "login old")
        XCTAssertFalse(fileManager.fileExists(atPath: login.appendingPathComponent("new name.txt").path))

        await attempt("delete file") { try await service.deleteFile(try RemoteURL(location: location, path: "/docs/same name.txt"), session: session) }
        XCTAssertFalse(fileManager.fileExists(atPath: absolute.appendingPathComponent("same name.txt").path))
        XCTAssertEqual(try? String(contentsOf: login.appendingPathComponent("same name.txt"), encoding: .utf8), "login same")

        await attempt("remove directory") { try await service.removeDirectory(try RemoteURL(location: location, path: "/docs/sub dir"), session: session) }
        XCTAssertFalse(fileManager.fileExists(atPath: absolute.appendingPathComponent("sub dir").path))
        XCTAssertTrue(fileManager.fileExists(atPath: login.appendingPathComponent("sub dir").path))

        // The panel lists the directory that the commands changed.
        let listed = try await service.list(docs, session: session)
        XCTAssertEqual(Set(listed.map(\.name)), ["new folder", "new name.txt", "upload with spaces.bin"])
        XCTAssertEqual(Set(try fileManager.contentsOfDirectory(atPath: login.path)), ["old name.txt", "same name.txt", "sub dir"])
    }

    func testStartPathMeansTheSameDirectoryForListingAndMutations() async throws {
        let (server, service, session) = try await startLoginDirectoryServer(startPath: "/var/www")
        defer { server.stop() }
        defer { Task { await service.disconnect(session) } }
        let location = session.location
        let start = try RemoteURL(location: location, path: location.path)
        let absolute = server.remote.appendingPathComponent("var/www")
        let login = server.remote.appendingPathComponent("home/user/var/www")

        let listed = try await service.list(start, session: session)
        XCTAssertEqual(listed.first { $0.name == "index.html" }?.size, Int64("absolute www".utf8.count))
        await attempt("create directory") { try await service.createDirectory(at: start, named: "new folder", session: session) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: absolute.appendingPathComponent("new folder").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: login.appendingPathComponent("new folder").path))
        await attempt("delete file") { try await service.deleteFile(try RemoteURL(location: location, path: "/var/www/index.html"), session: session) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: absolute.appendingPathComponent("index.html").path))
        XCTAssertEqual(try? String(contentsOf: login.appendingPathComponent("index.html"), encoding: .utf8), "login www")
        let afterMutations = try await service.list(start, session: session)
        XCTAssertEqual(afterMutations.map(\.name), ["new folder"])
    }

    func testBundledLibcurlRejectsUntrustedFTPSCertificateWithoutPublishingDownload() async throws {
        let server = try FTPTestServer(payload: Data("must not publish".utf8))
        defer { server.stop() }
        try server.start()
        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("rejected.txt")

        do {
            _ = try await service.download(try RemoteURL(location: location, path: "/payload file.txt"), session: session, to: destination)
            XCTFail("An untrusted FTPS certificate must be rejected.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .transportFailed(60), "CURLE_PEER_FAILED_VERIFICATION should be surfaced.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testBundledLibcurlCancellationDoesNotPublishPartialDownload() async throws {
        let server = try FTPTestServer(payload: Data(repeating: 0x61, count: 32 * 1024 * 1024), slow: true)
        defer { server.stop() }
        try server.start()
        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("cancelled.txt")
        let relay = TaskCancellationRelay()
        let trigger = ComparisonCancellationTrigger()
        trigger.install { relay.cancel() }
        let task = Task {
            try await NetworkTransferProgress.$current.withValue({ bytes in
                if bytes > 0 { trigger.cancel() }
            }) {
                _ = try await service.download(try RemoteURL(location: location, path: "/payload file.txt"), session: session, to: destination)
            }
        }
        relay.install(task)
        do {
            _ = try await task.value
            XCTFail("A cancelled transfer must fail.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertTrue(trigger.wasTriggered, "Cancellation must follow actual transfer progress")
    }

    func testDownloadNeitherPublishesNorRemovesAFileThatReplacedItsHiddenFile() async throws {
        let server = try FTPTestServer(payload: Data(repeating: 0x61, count: 1024 * 1024))
        defer { server.stop() }
        try server.start()
        let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("file.bin")
        let once = OnceFlag()
        var failure: LocalCopyExecutionFailure?
        do {
            _ = try await NetworkTransferProgress.$current.withValue({ bytes in
                guard bytes > 0, once.claim(),
                      let hidden = try? FileManager.default.contentsOfDirectory(atPath: directory.path).first else { return }
                replaceFile(at: directory.appendingPathComponent(hidden), with: "foreign", temporary: directory)
            }) {
                try await service.download(try RemoteURL(location: location, path: "/payload file.txt"), session: session, to: destination)
            }
            XCTFail("The hidden file was replaced")
        } catch {
            failure = error as? LocalCopyExecutionFailure
            XCTAssertNotNil(failure, "\(error)")
        }
        XCTAssertTrue(once.isClaimed)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names.map { try? String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }, ["foreign"])
        XCTAssertFalse(names.contains("file.bin"))
        XCTAssertEqual(failure?.affectedPaths.map(\.lastPathComponent), names)
        XCTAssertEqual(failure?.disposition, .partialUncertain)
    }

    func testListingParserBoundsResponseAndLineLengths() {
        let tooManyLines = Data(String(repeating: "x\n", count: FTPDirectoryListingParser.maximumResponseLineCount + 1).utf8)
        XCTAssertThrowsError(try FTPDirectoryListingParser.parse(tooManyLines)) {
            XCTAssertEqual($0 as? FTPConnectionError, .directoryListingTooLarge)
        }

        let tooLongLine = Data(repeating: 0x78, count: FTPDirectoryListingParser.maximumLineBytes + 1)
        XCTAssertThrowsError(try FTPDirectoryListingParser.parse(tooLongLine)) {
            XCTAssertEqual($0 as? FTPConnectionError, .directoryListingTooLarge)
        }
    }

    func testUploadCollisionLookupRejectsUnsupportedOrDuplicateEntries() throws {
        XCTAssertEqual(
            try FTPDirectoryListingParser.uploadTarget(named: "special.bin", in: Data("type=os.unix=slink; special.bin\r\n".utf8)),
            .unsupported
        )
        XCTAssertEqual(
            try FTPDirectoryListingParser.uploadTarget(named: "duplicate.bin", in: Data("type=file;size=1; duplicate.bin\r\ntype=file;size=2; duplicate.bin\r\n".utf8)),
            .ambiguous
        )
        XCTAssertThrowsError(try FTPDirectoryListingParser.uploadTarget(named: "target", in: Data("not an MLSD record\r\n".utf8))) {
            XCTAssertEqual($0 as? FTPConnectionError, .directoryListingFailed)
        }
    }

    func testServiceRejectsRemoteURLFromAnotherSessionAndNonFileDownloadTarget() async throws {
        let service = FTPConnectionService(backend: RecordingFTPBackend())
        let first = try RemoteLocation(scheme: .ftps, host: "one.test")
        let second = try RemoteLocation(scheme: .ftps, host: "two.test")
        let session = try await service.connect(to: first, credentials: SessionCredentials(username: "user", password: "secret"))

        do {
            _ = try await service.list(try RemoteURL(location: second), session: session)
            XCTFail("A URL from another session must be rejected.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .notConnected)
        }

        do {
            _ = try await service.download(try RemoteURL(location: first), session: session, to: URL(string: "https://example.test/file")!)
            XCTFail("Downloads must target a local file URL.")
        } catch let error as FTPConnectionError {
            XCTAssertEqual(error, .transferDenied)
        }
    }

    func testListingLimitErrorUsesEnglishAndCzechLocalization() {
        let key = "ftp.error.listingTooLarge"
        XCTAssertEqual(L10n.string(key, locale: Locale(identifier: "en")), "The FTP directory listing exceeded the safe size limit.")
        XCTAssertNotEqual(L10n.string(key, locale: Locale(identifier: "cs")), key)
        XCTAssertNotEqual(L10n.string(key, locale: Locale(identifier: "cs")), L10n.string(key, locale: Locale(identifier: "en")))
        XCTAssertEqual(FTPConnectionError.directoryListingTooLarge.errorDescription, L10n.string(key))
    }

    // MARK: - #182: sorting, unusable names, servers without MLSD

    @MainActor
    func testFTPPanelSortsLoadedEntriesForEveryColumnWithoutListingAgain() async throws {
        let server = try FTPTestServer(payload: Data("p".utf8))
        defer { server.stop() }
        try server.start()
        try writeSortFixture(in: server.remote)
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        let panel = PanelModel(directory: try ownedTemporaryDirectory())
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        panel.attachFTPReadOnly(service: service, location: session.location, session: session)
        try await awaitState(of: panel, description: "FTP listing") { !panel.isLoading && !panel.entries.isEmpty }
        XCTAssertNil(panel.loadError)
        let listings = server.listingCommandCount

        for key in FileSortKey.allCases {
            for ascending in [true, false] {
                panel.setSortOrder(for: key, ascending: ascending)
                XCTAssertFalse(panel.isLoading, "\(key) must re-sort the loaded entries")
                let expected = FileEntrySorting.sorted(panel.entries, by: FileSortOrder(key: key, ascending: ascending))
                XCTAssertEqual(panel.entries.map(\.name), expected.map(\.name), "\(key) ascending: \(ascending)")
            }
        }
        panel.setSortOrder(for: .size, ascending: false)
        XCTAssertEqual(panel.entries.filter { !$0.isDirectory }.map(\.name), ["b.zip", "c.md", "a.txt", "payload file.txt"])
        panel.setSortOrder(for: .modified, ascending: true)
        XCTAssertEqual(panel.entries.filter { !$0.isDirectory }.map(\.name), ["b.zip", "a.txt", "c.md", "payload file.txt"])
        try await awaitState(of: panel, description: "no listing in flight") { !panel.isLoading }
        XCTAssertEqual(server.listingCommandCount, listings, "Sorting must not list the server again: \(server.commands)")
    }

    @MainActor
    func testFTPPanelListsEveryOtherEntryWhenNamesAreNotUTF8OrUnsafe() async throws {
        let server = try FTPTestServer(payload: Data("p".utf8), rawPercentNames: true)
        defer { server.stop() }
        try server.start()
        // Listed as the Latin-1 bytes "caf\u{E9}.txt", which are not UTF-8.
        try Data("legacy".utf8).write(to: server.remote.appendingPathComponent("caf%E9.txt"))
        try Data("bell".utf8).write(to: server.remote.appendingPathComponent("bad\u{7}name.txt"))
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        let panel = PanelModel(directory: try ownedTemporaryDirectory())
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        panel.attachFTPReadOnly(service: service, location: session.location, session: session)
        try await awaitState(of: panel, description: "FTP listing") { !panel.isLoading }

        XCTAssertNil(panel.loadError)
        XCTAssertEqual(Set(panel.entries.map(\.name)), ["folder name", "payload file.txt"])
        XCTAssertEqual(panel.skippedRemoteEntryCount, 2)
        XCTAssertEqual(panel.remoteSkippedNotice, L10n.string("status.skippedRemoteItems", 2))
        let english = L10n.string("status.skippedRemoteItems", locale: Locale(identifier: "en"), 2)
        let czech = L10n.string("status.skippedRemoteItems", locale: Locale(identifier: "cs"), 2)
        XCTAssertTrue(english.contains("2") && czech.contains("2"))
        XCTAssertNotEqual(english, czech)

        // A valid sibling of a skipped name still downloads: the skipped names were read
        // and differ from it, so the lookup is exact.
        let target = try temporaryDirectory()
        let transfer = FTPTransferService(service: service, session: session)
        let request = RemoteCopyRequest(service: transfer, uploading: false, paths: [URL(fileURLWithPath: "/payload file.txt")],
            target: target, location: session.location, localIdentities: [try FileObjectIdentity.capture(at: target)],
            sourceTabID: UUID(), destinationTabID: UUID())
        _ = try await RemoteTransferEngine(service: transfer).copy(request,
            runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()),
            progress: { _ in }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("payload file.txt")), Data("p".utf8))
    }

    /// #260: "é" as C3 A9 and "é" as 65 CC 81 are two items on a byte-exact server.
    /// Selecting one must never select, or delete, the other.
    @MainActor
    func testFTPPanelNeverSharesSelectionBetweenCanonicallyEquivalentNames() async throws {
        let server = try FTPTestServer(payload: Data("p".utf8), rawPercentNames: true)
        defer { server.stop() }
        try server.start()
        try Data("composed".utf8).write(to: server.remote.appendingPathComponent("caf%C3%A9.txt"))
        try Data("decomposed".utf8).write(to: server.remote.appendingPathComponent("cafe%CC%81.txt"))
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        let panel = PanelModel(directory: try ownedTemporaryDirectory())
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        panel.attachFTPReadOnly(service: service, location: session.location, session: session)
        try await awaitState(of: panel, description: "FTP listing") { !panel.isLoading }

        for ascending in [true, false] {
            panel.setSortOrder(for: .name, ascending: ascending)
            panel.refreshListing()
            try await awaitState(of: panel, description: "FTP refresh") { !panel.isLoading }
            XCTAssertEqual(panel.skippedRemoteEntryCount, 2)
            XCTAssertTrue(try XCTUnwrap(panel.remoteSkippedNotice).contains("Unicode"))
            XCTAssertFalse(panel.entries.contains { $0.name.hasPrefix("caf") })
            let safe = try XCTUnwrap(panel.entries.first { $0.name == "payload file.txt" })
            panel.selection = [safe.id]
            XCTAssertEqual(panel.selectedEntries.map(\.id), [safe.id])
        }
        XCTAssertEqual(try Data(contentsOf: server.remote.appendingPathComponent("caf%C3%A9.txt")), Data("composed".utf8))
        XCTAssertEqual(try Data(contentsOf: server.remote.appendingPathComponent("cafe%CC%81.txt")), Data("decomposed".utf8))
    }


    @MainActor
    func testExactRemoteFTPRoot() async throws {
        let server = try FTPTestServer(payload: Data())
        defer { server.stop() }
        try server.start()
        try FileManager.default.createDirectory(at: server.remote.appendingPathComponent("caf\u{e9}"), withIntermediateDirectories: false)
        let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port, path: "/caf\u{e9}")
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        defer { Task { await service.disconnect(session) } }
        let panel = PanelModel(directory: try ownedTemporaryDirectory())
        try await awaitState(of: panel, description: "Local panel") { !panel.isLoading }
        panel.attachFTPReadOnly(service: service, location: location, session: session, initialEntries: [])
        let sibling = try RemotePath.url("/cafe\u{301}/child", at: location)
        XCTAssertThrowsError(try panel.validatedRemoteURL(sibling))
        panel.navigate(to: sibling)
        XCTAssertEqual(panel.loadError, L10n.string("error.remoteRootBoundary"))
        XCTAssertEqual(Data(panel.directory.path.utf8), Data(location.path.utf8))
        // A breadcrumb or typed path keeps the root's bytes. Through a file URL the NFC root
        // decomposes and is refused as a sibling, which is what the breadcrumb did before.
        panel.navigate(toPath: location.path + "/")
        try await awaitState(of: panel, description: "Root by path") { !panel.isLoading }
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(Data(panel.directory.path.utf8), Data(location.path.utf8))
        panel.navigate(to: URL(fileURLWithPath: location.path))
        XCTAssertEqual(panel.loadError, L10n.string("error.remoteRootBoundary"))
        do {
            try await service.createDirectory(at: RemoteURL(location: location, path: "/cafe\u{301}"), named: "outside", session: session)
            XCTFail("Accepted sibling root")
        } catch FTPConnectionError.invalidLocation {}
        XCTAssertFalse(server.commands.contains("MKD"))
    }

    func testMLSDRecordsAreDecodedOneLineAtATime() throws {
        var data = Data("type=dir;modify=20260927120000; folder name\r\n".utf8)
        data += Data("type=file;size=3; caf".utf8) + Data([0xE9]) + Data(".txt\r\n".utf8)
        data += Data("type=file;size=1; bad\u{7}name\r\n".utf8)
        data += Data("size=1; no type\r\n".utf8)
        data += Data("type=file;size=7;modify=20260927120000; payload file.txt\r\n".utf8)

        let listing = try FTPDirectoryListingParser.listing(data, format: .machine)
        XCTAssertEqual(listing.entries.map(\.name), ["folder name", "payload file.txt"])
        XCTAssertEqual(listing.skippedCount, 3)
        XCTAssertEqual(listing.unreadableCount, 1, "Only the record without a type could hide a valid name")
        XCTAssertTrue(listing.isExact)
        XCTAssertThrowsError(try listing.completeEntries(of: "/docs")) {
            XCTAssertEqual($0 as? RemoteListingError, .incomplete("/docs", 3))
            XCTAssertTrue($0.localizedDescription.contains("/docs"))
        }
        XCTAssertThrowsError(try listing.lookupEntries(of: "/docs"))
        XCTAssertThrowsError(try FTPDirectoryListingParser.parse(data)) {
            XCTAssertEqual($0 as? FTPConnectionError, .directoryListingFailed)
        }
        // An upload lookup ignores a name that is not UTF-8: it is never the target name.
        let lookup = Data("type=file;size=3; caf".utf8) + Data([0xE9]) + Data(".txt\r\ntype=file;size=1; café.txt\r\n".utf8)
        XCTAssertEqual(try FTPDirectoryListingParser.uploadTarget(named: "café.txt", in: lookup), .file)
    }

    func testUnixLISTRecordsKeepExactNamesAndSkipUnreadableRecords() throws {
        let listing = Data([
            "total 12",
            "drwxr-xr-x   2 user     group          4096 Dec  3 10:00 folder name",
            "-rw-r--r--   1 user     group            42 Dec  3 10:00 two  spaces.txt",
            "-rw-r--r--   1 user     group             7 Jan 17  2024 trailing space ",
            "lrwxrwxrwx   1 user     group            16 Dec  3 10:00 shortcut -> payload file.txt",
            "-rw-r--r--   1 user     group             1 Dec  3 10:00  leading space.txt",
            "not a listing record",
            "lrwxrwxrwx   1 user     group            16 Dec  3 10:00 a -> b -> c",
            "-rw-r--r--   1 user     group             1 Dec  3 10:00 bad\u{7}name"
        ].joined(separator: "\r\n").utf8)
            + Data("\r\n-rw-r--r--   1 user     group             3 Dec  3 10:00 caf".utf8) + Data([0xE9]) + Data(".txt\r\n".utf8)

        let parsed = try FTPDirectoryListingParser.listing(listing, format: .unix)
        let entries = parsed.entries
        XCTAssertEqual(entries.map(\.name).sorted(), ["folder name", "shortcut", "trailing space ", "two  spaces.txt"])
        XCTAssertFalse(parsed.isExact)
        XCTAssertEqual(parsed.skippedCount, 5)
        XCTAssertEqual(parsed.unreadableCount, 3, "Leading space, unknown record and two arrows hide their names")
        let link = try XCTUnwrap(entries.first { $0.name == "shortcut" })
        XCTAssertFalse(link.isRegularFile)
        XCTAssertFalse(link.isDirectory)
        XCTAssertTrue(try XCTUnwrap(entries.first { $0.name == "folder name" }).isDirectory)
        let file = try XCTUnwrap(entries.first { $0.name == "two  spaces.txt" })
        XCTAssertTrue(file.isRegularFile)
        XCTAssertEqual(file.size, 42)
        let old = try XCTUnwrap(entries.first { $0.name == "trailing space " }).modified
        XCTAssertEqual(old, Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: TimeZone(secondsFromGMT: 0), year: 2024, month: 1, day: 17)))
        XCTAssertThrowsError(try parsed.completeEntries(of: "/")) {
            XCTAssertEqual($0 as? FTPConnectionError, .exactLookupUnavailable)
        }
    }

    @MainActor
    func testServerWithoutMLSDListsAndDownloadsThroughLIST() async throws {
        let payload = Data("payload over LIST".utf8)
        let server = try FTPTestServer(payload: payload, noMLSD: true)
        defer { server.stop() }
        try server.start()
        try Data("spaced".utf8).write(to: server.remote.appendingPathComponent("two  spaces.txt"))
        try FileManager.default.createSymbolicLink(atPath: server.remote.appendingPathComponent("shortcut").path,
                                                   withDestinationPath: "payload file.txt")
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        let panel = PanelModel(directory: try ownedTemporaryDirectory())
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        panel.attachFTPReadOnly(service: service, location: session.location, session: session)
        try await awaitState(of: panel, description: "FTP LIST listing") { !panel.isLoading }

        XCTAssertNil(panel.loadError)
        XCTAssertEqual(Set(panel.entries.map(\.name)), ["folder name", "payload file.txt", "shortcut", "two  spaces.txt"])
        XCTAssertEqual(panel.skippedRemoteEntryCount, 0)
        XCTAssertEqual(server.commands.filter { $0 == "MLSD" || $0 == "LIST" }, ["MLSD", "LIST"])
        let link = try XCTUnwrap(panel.entries.first { $0.name == "shortcut" })
        XCTAssertFalse(link.isDirectory)
        XCTAssertEqual(link.selectionSize, .unavailable, "A link must never look like a file to download")
        XCTAssertTrue(try XCTUnwrap(panel.entries.first { $0.name == "folder name" }).isDirectory)
        XCTAssertEqual(panel.entries.first { $0.name == "payload file.txt" }?.size, Int64(payload.count))

        // The app's download path: plan, stream and publish one file.
        let target = try temporaryDirectory()
        let transfer = FTPTransferService(service: service, session: session)
        let request = RemoteCopyRequest(service: transfer, uploading: false, paths: [URL(fileURLWithPath: "/payload file.txt")],
            target: target, location: session.location, localIdentities: [try FileObjectIdentity.capture(at: target)],
            sourceTabID: UUID(), destinationTabID: UUID())
        do {
            _ = try await RemoteTransferEngine(service: transfer).copy(request,
                runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()),
                progress: { _ in }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
        } catch {
            XCTFail("Download through LIST failed: \(error.localizedDescription)")
        }
        XCTAssertEqual(try? Data(contentsOf: target.appendingPathComponent("payload file.txt")), payload)
    }

    @MainActor
    func testServerWithoutMLSDRefusesOperationsThatNeedAnExactLookup() async throws {
        let server = try FTPTestServer(payload: Data("keep".utf8), noMLSD: true)
        defer { server.stop() }
        try server.start()
        let remote = server.remote
        let fileManager = FileManager.default
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        let location = session.location
        let root = try RemoteURL(location: location)
        let file = try RemoteURL(location: location, path: "/payload file.txt")
        let folder = try RemoteURL(location: location, path: "/folder name")
        let local = try temporaryDirectory()
        let source = local.appendingPathComponent("upload.txt")
        try Data("new".utf8).write(to: source)
        let transfer = FTPTransferService(service: service, session: session)
        let engine = RemoteTransferEngine(service: transfer)
        let runner = SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls())
        func copy(_ paths: [URL], to target: URL, uploading: Bool) async throws {
            let request = RemoteCopyRequest(service: transfer, uploading: uploading, paths: paths, target: target, location: location,
                localIdentities: try (uploading ? paths : [target]).map { try FileObjectIdentity.capture(at: $0) },
                sourceTabID: UUID(), destinationTabID: UUID())
            _ = try await engine.copy(request, runner: runner, progress: { _ in }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
        }
        let operations: [(String, () async throws -> Void)] = [
            ("mkdir", { try await service.createDirectory(at: root, named: "new folder", session: session) }),
            ("delete file", { try await service.deleteFile(file, session: session) }),
            ("remove directory", { try await service.removeDirectory(folder, session: session) }),
            ("rename", { try await service.rename(file, to: try RemoteURL(location: location, path: "/renamed.txt"), session: session) }),
            ("upload", { try await service.upload(localFile: source, toDirectory: root, session: session) }),
            ("plan deletion", { _ = try await engine.remoteTree(["/payload file.txt"], forDeletion: true) }),
            ("tree upload", { try await copy([source], to: URL(fileURLWithPath: "/"), uploading: true) }),
            ("tree download", { try await copy([URL(fileURLWithPath: "/folder name")], to: local, uploading: false) })
        ]
        for (name, operation) in operations {
            do {
                try await operation()
                XCTFail("\(name) must be refused without MLSD")
            } catch {
                let message = error.localizedDescription
                XCTAssertNil(message.rangeOfCharacter(from: .decimalDigits), "\(name) must explain the refusal, not show a number: \(message)")
                XCTAssertEqual(message, FTPConnectionError.exactLookupUnavailable.localizedDescription, name)
            }
        }
        XCTAssertEqual(Set(try fileManager.contentsOfDirectory(atPath: remote.path)), ["folder name", "payload file.txt"])
        XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("payload file.txt")), Data("keep".utf8))
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: local.path), ["upload.txt"])
    }

    @MainActor
    func testRefusedDirectoryIsNotListedAgainWithLIST() async throws {
        let server = try FTPTestServer(payload: Data("p".utf8))
        defer { server.stop() }
        try server.start()
        try FileManager.default.createDirectory(at: server.remote.appendingPathComponent("mlsd-denied"), withIntermediateDirectories: false)
        let (service, session) = try await connectPlainFTP(server)
        defer { Task { await service.disconnect(session) } }
        for path in ["/mlsd-denied", "/missing"] {
            do {
                _ = try await service.listing(try RemoteURL(location: session.location, path: path), session: session)
                XCTFail("\(path) must not list")
            } catch {
                XCTAssertNotEqual(error as? FTPConnectionError, .exactLookupUnavailable, path)
            }
        }
        // The server still answers MLSD, so exact lookups keep working.
        _ = try await service.list(try RemoteURL(location: session.location), session: session)
        try await service.createDirectory(at: try RemoteURL(location: session.location), named: "new", session: session)
        XCTAssertFalse(server.commands.contains("LIST"), "\(server.commands)")
    }

    /// #197: a server that stops answering on the kept connection fails a listing and an
    /// MLST lookup within the configured timeout, not libcurl's 60 s default, and the
    /// session reconnects once the server answers again.
    func testStalledFTPServerOnTheKeptConnectionTimesOutWithinTheConfiguredLimit() async throws {
        for scheme in [RemoteProtocol.ftp, .ftps] {
            let server = try FTPTestServer(payload: Data("p".utf8))
            defer { server.stop() }
            try server.start()
            let location = try RemoteLocation(scheme: scheme, host: "127.0.0.1", port: server.port)
            let service = FTPConnectionService(options: FTPConnectionOptions(timeout: .seconds(2), allowInsecureFTP: true),
                                               backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
            let root = try RemoteURL(location: location)
            let payload = try RemoteURL(location: location, path: "/payload file.txt")
            let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
            for request in ["listing", "lookup"] {
                _ = try await service.list(root, session: session)
                try server.pause()
                let start = ProcessInfo.processInfo.systemUptime
                do {
                    if request == "listing" { _ = try await service.list(root, session: session) }
                    else { _ = try await service.entry(at: payload, session: session) }
                    XCTFail("A stalled server must time out: \(scheme) \(request)")
                } catch {
                    XCTAssertEqual(error as? FTPConnectionError, .timedOut, "\(scheme) \(request): \(error)")
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                server.resume()
                XCTAssertLessThan(elapsed, 8, "\(scheme) \(request): the configured 2 s limit applies")
                XCTAssertGreaterThanOrEqual(elapsed, 1.5, "\(scheme) \(request)")
                let entry = try await service.entry(at: payload, session: session)
                XCTAssertEqual(entry?.isRegularFile, true, "\(scheme) \(request)")
            }
            XCTAssertEqual(server.controlConnectionCount, 3, "\(scheme): a timed-out connection is not reused: \(server.commands)")
        }
    }

    /// #197: the MLST reply is read among every response line of the request: a greeting,
    /// a login message, a refused `AUTH TLS` or `PWD`, or a CWD message never answers it.
    func testMLSTReplyIsReadAmongTheOtherRepliesOfTheRequest() throws {
        func reply(_ lines: [String]) throws -> FTPDirectoryListingParser.LookupReply {
            try FTPDirectoryListingParser.lookupReply(Data((lines.joined(separator: "\r\n") + "\r\n").utf8), name: "a.txt")
        }
        let login = ["220-Welcome", " type=dir;x=y; banner", "220 Ready", "500 AUTH TLS not understood", "234 AUTH SSL OK",
                     "331 Password", "230-Hello", " a=b c", "230 Logged in", "550 PWD refused"]
        let found = try reply(login + ["250-Listing /R/a.txt", " type=OS.unix=slink;size=3;modify=20260101000000; /R/a.txt", "250 End",
                                       "250-Directory message", " note=x y", "here", "250 CWD ok"])
        guard case .entry(let entry) = found else { return XCTFail("\(found)") }
        XCTAssertEqual(entry.name, "a.txt")
        XCTAssertTrue(entry.isSymbolicLink)
        XCTAssertFalse(entry.isDirectory)
        let folder = try reply(["250-Listing", " Type=cdir;Modify=20260101000000; /R", "250 End", "250 CWD ok"])
        guard case .entry(let directory) = folder else { return XCTFail("\(folder)") }
        XCTAssertTrue(directory.isDirectory)
        XCTAssertEqual(try reply(login + ["550 No such file", "250 CWD ok"]), .missing)
        XCTAssertEqual(try reply(["220 Ready", "230 Logged in", "502 Not implemented", "250 CWD ok"]), .unsupported)
        // A login refusal before a successful lookup does not hide it; a reply nobody expects fails.
        XCTAssertEqual(try reply(["550 PWD refused", "250-Listing", " type=file;size=1; /a.txt", "250 End"]),
                       .entry(RemoteEntry(name: "a.txt", isDirectory: false, size: 1, modified: nil, isRegularFile: true)))
        XCTAssertThrowsError(try reply(["220 Ready", "501 Syntax error", "250 CWD ok"]))
        XCTAssertThrowsError(try reply(["220 Ready", "250 CWD ok"]))
    }

    /// #215: FEAT and MFMT replies are read among the login and CWD replies of their request.
    func testFEATAndMFMTRepliesAreReadAmongTheOtherRepliesOfTheRequest() {
        func data(_ lines: [String]) -> Data { Data(lines.joined(separator: "\r\n").utf8 + Array("\r\n".utf8)) }
        let login = ["220-Welcome", " MFMT in a banner", "220 Ready", "331 Password", "230 Logged in", "550 PWD refused"]
        XCTAssertEqual(FTPDirectoryListingParser.features(data(login + ["211-Features:", " MDTM", " mfmt", " MLST type*;size*;", "211 End", "250 CWD ok"])),
                       ["MDTM", "MFMT", "MLST"])
        XCTAssertFalse(FTPDirectoryListingParser.features(data(login + ["500 FEAT not understood", "250 CWD ok"])).contains("MFMT"))
        XCTAssertFalse(FTPDirectoryListingParser.features(data(login + ["211 No features", "250 CWD ok"])).contains("MFMT"))
        XCTAssertTrue(FTPDirectoryListingParser.lastReply(data(login + ["213 Modify=20010203040506; /a.txt", "250 CWD ok"]), is: "213"))
        XCTAssertFalse(FTPDirectoryListingParser.lastReply(data(login + ["550 Not allowed", "250 CWD ok"]), is: "213"))
        XCTAssertFalse(FTPDirectoryListingParser.lastReply(data(login + ["250 CWD ok"]), is: "213"))
        XCTAssertEqual(FTPDirectoryListingParser.machineStamp(Date(timeIntervalSince1970: 981_173_106.9)), "20010203040506")
    }

    /// #197: each session logs in on its own connection with its own credentials. A request
    /// after `disconnect` fails without connecting, and no password reaches an error or the
    /// server's output.
    func testFTPSessionsNeverShareConnectionsOrCredentialsAndDisconnectEndsTheSession() async throws {
        for scheme in [RemoteProtocol.ftp, .ftps] {
            let server = try FTPTestServer(payload: Data("p".utf8))
            defer { server.stop() }
            try server.start()
            let location = try RemoteLocation(scheme: scheme, host: "127.0.0.1", port: server.port)
            let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                               backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
            let root = try RemoteURL(location: location)
            let first = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
            _ = try await service.list(root, session: first)
            XCTAssertEqual(server.controlConnectionCount, 1, "\(scheme)")

            let wrongPassword = "wrong-197-" + UUID().uuidString
            let second = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: wrongPassword))
            do {
                _ = try await service.list(root, session: second)
                XCTFail("A session must log in with its own password: \(scheme)")
            } catch {
                XCTAssertEqual(error as? FTPConnectionError, .authenticationFailed, "\(scheme)")
                XCTAssertFalse(error.localizedDescription.contains(wrongPassword))
                XCTAssertFalse(String(describing: error).contains(wrongPassword))
            }
            XCTAssertEqual(server.controlConnectionCount, 2, "The second session needs its own connection: \(scheme)")
            _ = try await service.list(root, session: first)
            XCTAssertEqual(server.controlConnectionCount, 2, "The first session keeps its connection: \(scheme)")

            await service.disconnect(first)
            do {
                _ = try await service.list(root, session: first)
                XCTFail("A disconnected session must not list: \(scheme)")
            } catch {
                XCTAssertEqual(error as? FTPConnectionError, .notConnected, "\(scheme)")
            }
            await service.disconnect(second)
            XCTAssertEqual(server.controlConnectionCount, 2, "No request connects after disconnect: \(scheme)")
            // The handle of the disconnected session closes its connection.
            let end = ProcessInfo.processInfo.systemUptime + 5
            while !server.commands.contains("QUIT"), ProcessInfo.processInfo.systemUptime < end { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(server.commands.contains("QUIT"), "\(scheme): \(server.commands)")
            XCTAssertFalse(server.readDiagnostics().contains(wrongPassword))
            XCTAssertFalse(server.commands.joined(separator: "\n").contains(wrongPassword))
        }
    }

    /// #197: requests of one session wait for the running one, like SFTP. Cancelling a request
    /// that still waits removes it at once and leaves the transfer and its connection alone.
    func testCancellingQueuedFTPListingDoesNotDisturbTheRunningTransferOrItsConnection() async throws {
        for scheme in [RemoteProtocol.ftp, .ftps] {
            let payload = Data(repeating: 0x62, count: 8 * 1024 * 1024)
            let server = try FTPTestServer(payload: payload, slow: true)
            defer { server.stop() }
            try server.start()
            let location = try RemoteLocation(scheme: scheme, host: "127.0.0.1", port: server.port)
            let backend = LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL)
            let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true), backend: backend)
            let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
            defer { Task { await service.disconnect(session) } }
            let root = try RemoteURL(location: location)
            _ = try await service.list(root, session: session)

            let destination = try temporaryDirectory().appendingPathComponent("download.bin")
            let started = expectation(description: "\(scheme) download in progress")
            started.assertForOverFulfill = false
            let trigger = ComparisonCancellationTrigger()
            trigger.install { started.fulfill() }
            let finished = ComparisonCancellationTrigger()
            let download = Task {
                defer { finished.cancel() }
                return try await NetworkTransferProgress.$current.withValue({ bytes in if bytes > 128 * 1024 { trigger.cancel() } }) {
                    try await service.download(try RemoteURL(location: location, path: "/payload file.txt"), session: session, to: destination)
                }
            }
            await fulfillment(of: [started], timeout: 10)
            let queued = expectation(description: "\(scheme) listing waits for the download")
            await backend.setRequestQueuedObserverForTesting(session) { queued.fulfill() }
            let listing = Task { try await service.list(root, session: session) }
            await fulfillment(of: [queued], timeout: 5)
            listing.cancel()
            do {
                _ = try await listing.value
                XCTFail("A cancelled waiting listing must fail: \(scheme)")
            } catch {
                XCTAssertTrue(error is CancellationError || error as? FTPConnectionError == .cancelled, "\(scheme): \(error)")
            }
            XCTAssertFalse(finished.wasTriggered, "The waiting request must end before the transfer: \(scheme)")

            let result = try await download.value
            XCTAssertEqual(result.byteCount, Int64(payload.count))
            XCTAssertEqual(try Data(contentsOf: destination), payload)
            let next = try await service.list(root, session: session)
            XCTAssertTrue(next.contains { $0.name == "payload file.txt" })
            XCTAssertEqual(server.controlConnectionCount, 1, "\(scheme): \(server.commands)")
        }
    }

    private func writeSortFixture(in directory: URL) throws {
        // Name, size, extension and date orders all differ.
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for (name, size, age) in [("b.zip", 300, 3_000.0), ("a.txt", 20, 2_000.0), ("c.md", 100, 1_000.0)] {
            let url = directory.appendingPathComponent(name)
            try Data(repeating: 0x61, count: size).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("z folder"), withIntermediateDirectories: false)
    }

    private func connectPlainFTP(_ server: FTPTestServer) async throws -> (FTPConnectionService, RemoteSession) {
        let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port)
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        return (service, session)
    }

    /// Starts a server whose sessions begin in `/home/user`, with the same names in
    /// `/docs` and `/home/user/docs` (and in `/var/www` and `/home/user/var/www`).
    private func startLoginDirectoryServer(startPath: String = "/") async throws -> (FTPTestServer, FTPConnectionService, RemoteSession) {
        let server = try FTPTestServer(payload: Data("root payload".utf8), loginDirectory: "/home/user")
        do {
            try server.start()
            for (base, label) in [(server.remote, "absolute"), (server.remote.appendingPathComponent("home/user"), "login")] {
                let docs = base.appendingPathComponent("docs")
                try FileManager.default.createDirectory(at: docs.appendingPathComponent("sub dir"), withIntermediateDirectories: true)
                try Data("\(label) same".utf8).write(to: docs.appendingPathComponent("same name.txt"))
                try Data("\(label) old".utf8).write(to: docs.appendingPathComponent("old name.txt"))
                let www = base.appendingPathComponent("var/www")
                try FileManager.default.createDirectory(at: www, withIntermediateDirectories: true)
                try Data("\(label) www".utf8).write(to: www.appendingPathComponent("index.html"))
            }
            let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port, path: startPath)
            let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
            let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
            return (server, service, session)
        } catch {
            server.stop()
            throw error
        }
    }

    private func attempt(_ operation: String, _ body: () async throws -> Void) async {
        do { try await body() } catch { XCTFail("\(operation) failed: \(error)") }
    }

    private func stagedUploads(in root: URL) throws -> [String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path))
        return enumerator.compactMap { $0 as? String }.filter { ($0 as NSString).lastPathComponent.hasPrefix(".RangeCommander-") }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommanderFTP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class RecordingFTPBackend: FTPTransportBackend, @unchecked Sendable {
    var options: FTPConnectionOptions?

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        self.options = options
        return RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { [] }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        TransferResult(destination: localURL, byteCount: 0)
    }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession, options: FTPConnectionOptions) async throws {}

    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws {}

    func disconnect(_ session: RemoteSession) async {}
}

/// The latest output of the fixture server, read as it arrives.
private final class FTPTestServerOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > 64 * 1024 { data.removeFirst(data.count - 64 * 1024) }
    }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

final class FTPTestServer {
    let certificateURL: URL
    private let keyURL: URL
    private let scriptURL: URL
    private let directory: URL
    private let payloadURL: URL
    private let slow: Bool
    private let loginDirectory: String?
    private let fixtureCode: String?
    private let noMLSD: Bool
    private let noMLST: Bool
    private let userRoots: Bool
    private let rawPercentNames: Bool
    private let noMFMT: Bool
    private let mfmtFails: Bool
    private let noModifyFact: Bool
    private let modifyOffset: Int
    private let deadline: TimeInterval
    var childPID: Int32 { process.processIdentifier }
    var fixturePath: String { directory.path }
    var remote: URL { directory.appendingPathComponent("remote") }
    private let process = Process()
    private let exitGroup = DispatchGroup()
    private let output = Pipe()
    private let errorOutput = Pipe()
    private let diagnostics = FTPTestServerOutput()
    private(set) var port: Int = 0

    var pathCommands: [String] {
        let log = directory.appendingPathComponent("commands.log.paths")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Every command name the server received, in order.
    var commands: [String] {
        ((try? String(contentsOf: directory.appendingPathComponent("commands.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
    var listingCommandCount: Int { commands.filter { $0 == "MLSD" || $0 == "LIST" || $0 == "NLST" }.count }
    /// Control connections the server accepted (the fixture logs `CONNECT` for each).
    var controlConnectionCount: Int { commands.filter { $0 == "CONNECT" }.count }
    /// The path of every MFMT the server received (the fixture logs `MFMT-TARGET path`).
    var modificationTimeTargets: [String] {
        commands.filter { $0.hasPrefix("MFMT-TARGET ") }.map { String($0.dropFirst("MFMT-TARGET ".count)) }
    }

    /// `noMLSD` rejects MLSD and MLST with 500 and answers LIST in the Unix format.
    /// `noMLST` rejects only MLST with 500; MLSD still works.
    /// `rawPercentNames` lists a "%XX" in a fixture name as that raw byte.
    /// `noMFMT` leaves MFMT out of FEAT and rejects it; `mfmtFails` lists it but answers 550.
    init(payload: Data, slow: Bool = false, loginDirectory: String? = nil, fixtureCode: String? = nil,
         noMLSD: Bool = false, noMLST: Bool = false, rawPercentNames: Bool = false, userRoots: Bool = false,
         noMFMT: Bool = false, mfmtFails: Bool = false, noModifyFact: Bool = false, modifyOffset: Int = 0,
         deadline: TimeInterval = 5) throws {
        let fixtureBundle: Bundle
        #if SWIFT_PACKAGE
        fixtureBundle = .module
        #else
        fixtureBundle = Bundle(for: FTPConnectionServiceTests.self)
        #endif

        scriptURL = try XCTUnwrap(
            fixtureBundle.url(forResource: "ftp_test_server", withExtension: "py", subdirectory: "FTP"),
            "Missing required FTP test server script."
        )
        certificateURL = try XCTUnwrap(
            fixtureBundle.url(forResource: "server-cert", withExtension: "pem", subdirectory: "FTP"),
            "Missing required FTP test certificate."
        )
        keyURL = try XCTUnwrap(
            fixtureBundle.url(forResource: "server-key", withExtension: "pem", subdirectory: "FTP"),
            "Missing required FTP test key."
        )
        self.slow = slow
        self.loginDirectory = loginDirectory
        self.fixtureCode = fixtureCode
        self.noMLSD = noMLSD
        self.noMLST = noMLST
        self.userRoots = userRoots
        self.rawPercentNames = rawPercentNames
        self.noMFMT = noMFMT
        self.mfmtFails = mfmtFails
        self.noModifyFact = noModifyFact
        self.modifyOffset = modifyOffset
        self.deadline = deadline
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-FTP-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        payloadURL = directory.appendingPathComponent("payload.bin")
        try payload.write(to: payloadURL)
    }

    func start() throws {
        let pythonPath: String
        #if SWIFT_PACKAGE
        pythonPath = "/usr/bin/python3"
        #else
        guard let configuredPath = Bundle(for: FTPConnectionServiceTests.self)
            .object(forInfoDictionaryKey: "RC_TEST_PYTHON") as? String,
            !configuredPath.isEmpty else {
            throw NSError(
                domain: "FTPTestServer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The Xcode test bundle did not provide the selected Python interpreter in RC_TEST_PYTHON."]
            )
        }
        pythonPath = configuredPath
        #endif
        let python = URL(fileURLWithPath: pythonPath)
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw NSError(
                domain: "FTPTestServer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Required FTP test Python is not executable at \(python.path)."]
            )
        }
        process.executableURL = python
        process.arguments = [scriptURL.path, "--cert", certificateURL.path, "--key", keyURL.path, "--payload", payloadURL.path, "--root", remote.path]
        if let fixtureCode { process.arguments = ["-c", fixtureCode] }
        if slow { process.arguments?.append("--slow") }
        if let loginDirectory { process.arguments? += ["--login-dir", loginDirectory] }
        if noMLSD { process.arguments?.append("--no-mlsd") }
        if noMLST { process.arguments?.append("--no-mlst") }
        if userRoots { process.arguments?.append("--user-roots") }
        if rawPercentNames { process.arguments?.append("--raw-percent-names") }
        if noMFMT { process.arguments?.append("--no-mfmt") }
        if noModifyFact { process.arguments?.append("--no-modify-fact") }
        if modifyOffset != 0 { process.arguments?.append(contentsOf: ["--modify-offset", String(modifyOffset)]) }
        if mfmtFails { process.arguments?.append("--mfmt-fails") }
        if fixtureCode == nil { process.arguments? += ["--command-log", directory.appendingPathComponent("commands.log").path] }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errorOutput
        exitGroup.enter()
        process.terminationHandler = { [exitGroup] _ in exitGroup.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            exitGroup.leave()
            throw error
        }

        var line = Data()
        let end = ProcessInfo.processInfo.systemUptime + deadline
        while line.count < 100 && ProcessInfo.processInfo.systemUptime < end {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remaining = max(0, Int32((end - ProcessInfo.processInfo.systemUptime) * 1000))
            if poll(&descriptor, 1, remaining) <= 0 { break }
            let byte = output.fileHandleForReading.readData(ofLength: 1)
            if byte.isEmpty { break }
            line.append(byte)
            if byte.first == 0x0A { break }
        }
        guard let value = String(data: line, encoding: .utf8),
              value.hasPrefix("READY "),
              let port = Int(value.dropFirst("READY ".count).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            let graceful = stop(reportTimeout: false)
            let stderr = process.isRunning ? Data() : errorOutput.fileHandleForReading.readDataToEndOfFile()
            throw NSError(domain: "FTPTestServer", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "FTP test server readiness failed or timed out after \(deadline)s; executable=\(python.path); output=\(String(decoding: line, as: UTF8.self)); graceful shutdown=\(graceful); stderr=\(String(decoding: stderr, as: UTF8.self))"])
        }
        self.port = port
        // The server prints a line per command. Keep reading, or a full pipe blocks it.
        output.fileHandleForReading.readabilityHandler = { [diagnostics] handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { diagnostics.append(chunk) }
        }
    }

    /// Makes the server close every open control connection and any data connection in
    /// progress, and waits until it has.
    func dropControlConnections() throws {
        let drops = commands.filter { $0 == "DROP" }.count
        guard process.isRunning, kill(process.processIdentifier, SIGUSR1) == 0 else {
            throw NSError(domain: "FTPTestServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not signal the FTP test server."])
        }
        let end = ProcessInfo.processInfo.systemUptime + deadline
        while commands.filter({ $0 == "DROP" }).count == drops {
            guard ProcessInfo.processInfo.systemUptime < end else {
                throw NSError(domain: "FTPTestServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "The FTP test server did not drop its connections."])
            }
            usleep(10_000)
        }
    }

    /// Stops the server process (SIGSTOP), like a server that no longer answers; `resume()`
    /// or `stop()` continues it.
    func pause() throws {
        guard process.isRunning, kill(process.processIdentifier, SIGSTOP) == 0 else {
            throw NSError(domain: "FTPTestServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not stop the FTP test server."])
        }
    }

    func resume() {
        if process.isRunning { kill(process.processIdentifier, SIGCONT) }
    }

    func interrupt() {
        resume()
        if process.isRunning { process.terminate() }
        _ = exitGroup.wait(timeout: .now() + deadline)
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    @discardableResult
    func stop(reportTimeout: Bool = true) -> Bool {
        var graceful = true
        resume()
        if process.isRunning {
            process.terminate()
            if exitGroup.wait(timeout: .now() + deadline) == .timedOut, process.isRunning {
                graceful = false
                kill(process.processIdentifier, SIGKILL)
                _ = exitGroup.wait(timeout: .now() + deadline)
                if reportTimeout { XCTFail("FTP test server did not terminate within \(deadline)s; sent SIGKILL to owned child \(process.processIdentifier)") }
            }
        }
        if process.isRunning { XCTFail("FTP test server remained alive after SIGKILL: \(process.processIdentifier)") }
        output.fileHandleForReading.readabilityHandler = nil
        try? FileManager.default.removeItem(at: directory)
        return graceful
    }

    func readDiagnostics() -> String { diagnostics.text }

}

final class FTPTestServerSafetyTests: XCTestCase {
    func testStoreRejectsLinksAndReplacesRegularFiles() throws {
        let server = try FTPTestServer(payload: Data())
        defer { server.stop() }
        try server.start()
        let outside = server.remote.deletingLastPathComponent().appendingPathComponent("outside.txt")
        let missing = outside.appendingPathExtension("missing")
        let original = Data("outside original".utf8)
        try original.write(to: outside)
        for (name, destination) in [("escape", outside), ("dangling", missing)] {
            try FileManager.default.createSymbolicLink(at: server.remote.appendingPathComponent(name),
                                                       withDestinationURL: destination)
        }

        let ftp = try FixtureSocket(port: server.port)
        XCTAssertEqual(try ftp.reply(), "220")
        XCTAssertEqual(try ftp.command("USER user"), "331")
        XCTAssertEqual(try ftp.command("PASS test"), "230")
        XCTAssertEqual(try ftp.store("escape", "OVERWRITTEN"), "550")
        XCTAssertEqual(try Data(contentsOf: outside), original)
        XCTAssertEqual(try ftp.store("dangling", "CREATED"), "550")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        for value in ["long content", "short"] {
            XCTAssertEqual(try ftp.store("ordinary", value), "226")
            XCTAssertEqual(try Data(contentsOf: server.remote.appendingPathComponent("ordinary")), Data(value.utf8))
        }
        let ordinary = server.remote.appendingPathComponent("ordinary")
        try FileManager.default.createSymbolicLink(at: server.remote.appendingPathComponent("internal"),
                                                   withDestinationURL: ordinary)
        XCTAssertEqual(try ftp.store("internal", "changed"), "550")
        XCTAssertEqual(try Data(contentsOf: ordinary), Data("short".utf8))
        XCTAssertEqual(try ftp.command("RNFR /"), "550")
        XCTAssertEqual(try ftp.command("RNFR ordinary"), "350")
        XCTAssertEqual(try ftp.command("RNTO /"), "550")
        try FileManager.default.createSymbolicLink(at: server.remote.appendingPathComponent("parent"),
                                                   withDestinationURL: outside.deletingLastPathComponent())
        XCTAssertEqual(try ftp.store("parent/outside.txt", "changed"), "550")
        XCTAssertEqual(try ftp.command("NOOP"), "200")
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    func testFileAndDataCommandsRequireLogin() throws {
        let server = try FTPTestServer(payload: Data(), userRoots: true)
        defer { server.stop() }
        try server.start()
        for user in ["alice", "bob"] {
            try FileManager.default.createDirectory(at: server.remote.appendingPathComponent(user),
                                                    withIntermediateDirectories: false)
        }
        let secret = server.remote.appendingPathComponent("bob/secret.txt")
        let original = Data("private".utf8)
        try original.write(to: secret)
        let ftp = try FixtureSocket(port: server.port)
        XCTAssertEqual(try ftp.reply(), "220")
        // If EPSV succeeds on a broken server, complete the upload to check its effect on disk.
        XCTAssertEqual(try ftp.store("bob/secret.txt", "changed"), "530")
        XCTAssertEqual(try Data(contentsOf: secret), original)
        XCTAssertEqual(try ftp.command("PASS test"), "530")
        XCTAssertEqual(try ftp.command("USER alice"), "331")
        XCTAssertEqual(try ftp.command("PASS wrong"), "530")
        for command in ["MKD forbidden", "DELE forbidden", "RETR missing", "EPSV", "PASV"] {
            XCTAssertEqual(try ftp.command(command), "530", command)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.remote.appendingPathComponent("alice/forbidden").path))
        XCTAssertEqual(try ftp.command("USER alice"), "331")
        XCTAssertEqual(try ftp.command("PASS test"), "230")
        XCTAssertEqual(try ftp.command("USER bob"), "331")
        XCTAssertEqual(try ftp.command("DELE secret.txt"), "530")
        for command in ["STOR x", "MLSD"] {
            let session = try FixtureSocket(port: server.port)
            XCTAssertEqual(try session.reply(), "220")
            XCTAssertEqual(try session.command("USER alice"), "331")
            XCTAssertEqual(try session.command("PASS wrong"), "530")
            XCTAssertEqual(try session.command(command), "530", command)
        }
        XCTAssertEqual(try Data(contentsOf: secret), original)
    }
}

/// Plain loopback FTP, including commands that libcurl would never issue before login.
private final class FixtureSocket {
    private let handle: FileHandle
    private var line = ""

    init(port: Int) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0 else { throw POSIXError(.EINVAL) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = try XCTUnwrap(UInt16(exactly: port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func reply() throws -> String {
        var bytes = [UInt8]()
        while bytes.count < 1024 {
            var byte: UInt8 = 0
            let count = recv(handle.fileDescriptor, &byte, 1, 0)
            if count == 0 { throw POSIXError(.ECONNRESET) }
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if byte == 10 {
                line = String(decoding: bytes, as: UTF8.self)
                return String(line.prefix(3))
            }
            bytes.append(byte)
        }
        throw POSIXError(.EMSGSIZE)
    }

    func command(_ text: String) throws -> String {
        try handle.write(contentsOf: Data((text + "\r\n").utf8))
        return try reply()
    }

    func store(_ name: String, _ contents: String) throws -> String {
        let passive = try command("EPSV")
        guard passive == "229" else { return passive }
        let fields = line.components(separatedBy: "|")
        guard fields.count == 5 else { throw POSIXError(.EPROTO) }
        let port = try XCTUnwrap(Int(fields[3]))
        let data = try FixtureSocket(port: port)
        let status = try command("STOR " + name)
        guard status == "150" else { return status }
        try data.handle.write(contentsOf: Data(contents.utf8))
        try data.handle.close()
        return try reply()
    }
}
