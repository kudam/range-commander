import CryptoKit
import Darwin
import Foundation
import LibSSH2Bridge
import XCTest
@testable import RangeCommander

final class SFTPConnectionServiceTests: XCTestCase {
    func testBundledLibssh2Version() { XCTAssertEqual(String(cString: rc_sftp_version()), "1.11.1") }

    @MainActor
    func testUnavailableLoopbackKeepsDraftAndShowsConnectionDetail() async throws {
        let (manager, _) = managerFixture()
        manager.draft.name = "Loopback"; manager.draft.host = "127.0.0.1"; manager.draft.port = "1"
        manager.draft.username = "test"; manager.draft.password = "synthetic-password"
        let draft = manager.draft
        manager.connect()
        try await awaitState(of: manager, description: "unavailable loopback SFTP connect") { !manager.isConnecting }
        XCTAssertTrue(manager.statusMessage?.contains("127.0.0.1:1") == true)
        XCTAssertNotNil(manager.connectionErrorDetail)
        XCTAssertEqual(manager.draft, draft)
        manager.cancel()
        XCTAssertEqual(manager.draft, draft)
    }

    func testProfileDraftRejectsPortsOutsideTCPPortRange() {
        var draft = SFTPProfileDraft()
        draft.name = "Work"; draft.host = "sftp.example.test"; draft.username = "user"
        for port in ["0", "65536", "abc"] { draft.port = port; XCTAssertNil(draft.profile) }
        draft.port = "65535"; XCTAssertNotNil(draft.profile)
    }

    @MainActor
    func testFirstConnectionShowsFingerprintAndSavesProfileSecretsOnlyAfterTrust() async throws {
        let server = try serverFixture()
        let (manager, secrets) = managerFixture()
        try configure(manager, for: server)
        manager.draft.path = "  " + server.remote.path + "  "
        XCTAssertTrue(manager.saveProfile())
        var connected = false
        manager.onConnected = { _, location in
            XCTAssertEqual(location.path, server.remote.path)
            connected = true
        }
        manager.connect()
        try await awaitState(of: manager, description: "first SFTP trust prompt") { manager.showTrustConfirmation }
        XCTAssertEqual(manager.pendingFingerprint, SFTPConnectionService.fingerprint(of: server.hostKey))
        let id = try XCTUnwrap(manager.draft.id)
        XCTAssertNil(try secrets.read("hostkey", profileID: id))
        manager.trustAndConnect()
        try await awaitState(of: manager, description: "SFTP trust and connect") { connected || (!manager.isConnecting && manager.statusMessage != nil) }
        XCTAssertTrue(connected, manager.statusMessage ?? "No connection")
        XCTAssertEqual(try secrets.read("hostkey", profileID: id), String(openSSHPublicKey: server.hostKey))
        manager.cancel()
    }

    @MainActor
    func testChangedHostKeyStaysBlockedUntilExplicitReplacementAction() async throws {
        let server = try serverFixture()
        let (manager, secrets) = managerFixture()
        try configure(manager, for: server)
        let firstKey = server.hostKey
        let id = try XCTUnwrap(manager.draft.id)
        try secrets.write(String(openSSHPublicKey: firstKey), kind: "hostkey", profileID: id)
        var connections = 0
        manager.onConnected = { _, _ in connections += 1 }
        manager.connect()
        try await awaitState(of: manager, description: "initial SFTP connection") { connections == 1 }
        manager.cancel()
        try server.replaceHostKey()
        manager.connect()
        try await awaitState(of: manager, description: "changed host key prompt") { manager.changedKeyFingerprints != nil }
        XCTAssertEqual(manager.changedKeyEndpoint?.host, "127.0.0.1")
        XCTAssertEqual(manager.changedKeyEndpoint?.port, server.port)
        XCTAssertEqual(manager.changedKeyFingerprints?.old, SFTPConnectionService.fingerprint(of: firstKey))
        XCTAssertEqual(manager.changedKeyFingerprints?.new, SFTPConnectionService.fingerprint(of: server.hostKey))
        XCTAssertEqual(try secrets.read("hostkey", profileID: id), String(openSSHPublicKey: firstKey))
        XCTAssertEqual(connections, 1)
        manager.replaceChangedHostKey()
        try await awaitState(of: manager, description: "reconnected after host key replacement") { connections == 2 }
        XCTAssertEqual(try secrets.read("hostkey", profileID: id), String(openSSHPublicKey: server.hostKey))
        manager.cancel()
    }


    func testExactRemoteSFTPRoot() async throws {
        let server = try serverFixture()
        let root = server.remote.path + "/caf\u{e9}"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        let service = SFTPConnectionService(quarantine: .test)
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                  password: "range-commander-synthetic-password", trustedHostKey: server.hostKey, rootPath: root)
        do {
            _ = try await service.list(directory: server.remote.path + "/cafe\u{301}")
            XCTFail("Accepted sibling root")
        } catch SFTPConnectionError.invalidRemotePath {}
        await service.disconnect()
    }

    func testRoundTripAcrossServerRekey() async throws {
        let server = try serverFixture(extraConfig: ["RekeyLimit 1M", "LogVerbose *:ssh_set_newkeys*:*"])
        let service = try await connect(server)
        let source = server.local.appendingPathComponent("rekey.bin")
        let bytes = Data((0..<4_194_304).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        try await service.upload(localFile: source, toDirectory: server.remote.path)
        let remote = server.remote.appendingPathComponent(source.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: remote), bytes)
        let target = server.local.appendingPathComponent("received.bin")
        _ = try await service.download(remotePath: remote.path, to: target)
        await service.disconnect()
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertTrue(server.diagnostics.contains("rekeying "), "Expected OpenSSH to report a rekey")
    }

    func testTrustedConnectionListsDownloadsAndUploadsNewSpacedFile() async throws {
        let server = try serverFixture()
        let payload = Data("seed contents".utf8)
        try payload.write(to: server.remote.appendingPathComponent("seed file.txt"))
        let service = try await connect(server)
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed file.txt" && $0.isRegularFile && $0.size == 13 })
        let downloaded = server.local.appendingPathComponent("download.txt")
        let count = try await service.download(remotePath: server.remote.appendingPathComponent("seed file.txt").path, to: downloaded)
        XCTAssertEqual(count, UInt64(payload.count))
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
        let source = server.local.appendingPathComponent("upload with spaces.txt")
        let bytes = Data([0, 0x80, 0xff, 0x0a]) + Data("uploaded data".utf8)
        try bytes.write(to: source)
        try await service.upload(localFile: source, toDirectory: server.remote.path)
        XCTAssertEqual(try Data(contentsOf: server.remote.appendingPathComponent(source.lastPathComponent)), bytes)
        await service.disconnect()
    }

    func testSFTPInMemoryKeyDecodingWithGeneratedRSAAndEd25519Keys() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-key-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for type in ["rsa", "ed25519"] {
            let key = directory.appendingPathComponent(type)
            try SFTPTestServer.generateKey(at: key, type: type, passphrase: "fixture-passphrase")
            let data = try Data(contentsOf: key)
            XCTAssertNoThrow(try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: data, passphrase: "fixture-passphrase"))
            XCTAssertThrowsError(try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: data, passphrase: "wrong"))
        }
    }

    func testTrustedOpenSSHEd25519KeyConnectionListsAndRejectsWrongKey() async throws {
        let server = try serverFixture()
        let service = try await connect(server)
        _ = try await service.list(directory: server.remote.path)
        await service.disconnect()
        let wrong = server.directory.appendingPathComponent("wrong-user")
        try SFTPTestServer.generateKey(at: wrong)
        do {
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                credential: .privateKey(Data(contentsOf: wrong), passphrase: nil), trustedHostKey: server.hostKey)
            XCTFail("An unauthorized key must fail")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .authenticationFailed) }
        let connected = await service.isConnected
        XCTAssertFalse(connected)
    }

    func testEncryptedOpenSSHEd25519KeyUsesInMemoryPassphraseParser() async throws {
        for cipher in ["aes256-ctr", "aes128-ctr"] {
            let server = try serverFixture(passphrase: "fixture-passphrase", cipher: cipher)
            let data = try Data(contentsOf: server.userKey)
            _ = try SFTPPrivateKeyParser.authenticationMethod(username: server.username, data: data, passphrase: server.passphrase)
            let service = try await connect(server)
            _ = try await service.list(directory: server.remote.path)
            await service.disconnect()
            for passphrase in [nil, "wrong-passphrase"] {
                XCTAssertThrowsError(try SFTPPrivateKeyParser.authenticationMethod(username: server.username, data: data, passphrase: passphrase))
                do {
                    try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                        credential: .privateKey(data, passphrase: passphrase), trustedHostKey: server.hostKey)
                    XCTFail("An encrypted key must not work with a wrong or missing passphrase")
                } catch {
                    // #220: a missing and a wrong passphrase have their own errors, no longer `.invalidPrivateKey`.
                    XCTAssertEqual(error as? SFTPConnectionError, passphrase == nil ? .privateKeyPassphraseRequired : .privateKeyPassphraseWrong)
                }
            }
        }
    }

    func testOpenSSHRSAKeysWithAndWithoutPassphrase() async throws {
        for passphrase in [nil, "rsa-fixture-passphrase"] {
            let server = try serverFixture(passphrase: passphrase, keyType: "rsa")
            let service = try await connect(server)
            _ = try await service.list(directory: server.remote.path)
            await service.disconnect()
        }
    }

    func testPasswordAuthenticationRejectsWrongPasswordWithoutLeakingIt() async throws {
        let server = try serverFixture()
        let service = SFTPConnectionService(quarantine: .test)
        let password = "invalid-synthetic-password-\(UUID())"
        do {
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                       password: password, trustedHostKey: server.hostKey)
            XCTFail("A wrong password must fail")
        } catch {
            XCTAssertEqual(error as? SFTPConnectionError, .authenticationFailed)
            XCTAssertFalse(error.localizedDescription.contains(password))
        }
    }

    func testSuccessfulPasswordAuthenticationListsAndTransfers() async throws {
        let server = try serverFixture()
        let service = SFTPConnectionService(quarantine: .test)
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                  password: "range-commander-synthetic-password", trustedHostKey: server.hostKey,
                                  rootPath: server.remote.path)
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
        let destination = server.local.appendingPathComponent("password-download.txt")
        _ = try await service.download(remotePath: server.remote.appendingPathComponent("seed.txt").path, to: destination)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "seed")
        await service.disconnect()
    }

    @MainActor
    func testImportedPrivateKeyAndPassphrasePersistOnlyInKeychain() throws {
        let server = try serverFixture(passphrase: "fixture-passphrase")
        let (manager, secrets) = managerFixture()
        try configure(manager, for: server)
        manager.importPrivateKey(from: server.userKey)
        manager.draft.privateKeyPassphrase = server.passphrase ?? ""
        XCTAssertTrue(manager.saveProfile())
        let profileText = String(decoding: try JSONEncoder().encode(manager.profiles), as: UTF8.self)
        XCTAssertFalse(profileText.contains("BEGIN OPENSSH PRIVATE KEY"))
        XCTAssertFalse(profileText.contains("fixture-passphrase"))
        let id = try XCTUnwrap(manager.draft.id)
        let stored = try XCTUnwrap(secrets.read("privateKey", profileID: id))
        XCTAssertEqual(stored, try String(contentsOf: server.userKey, encoding: .utf8))
        XCTAssertEqual(try secrets.read("privateKeyPassphrase", profileID: id), server.passphrase)
        XCTAssertEqual(manager.profiles.first?.authenticationType, .privateKey)
        manager.cancel()
    }

    func testUnsupportedPrivateKeyFailsClosedAndOldProfilesDecodeAsPassword() throws {
        XCTAssertThrowsError(try SFTPPrivateKeyParser.authenticationMethod(username: "test", data: Data("invalid key".utf8), passphrase: nil))
        let id = UUID()
        let old = Data("{\"id\":\"\(id)\",\"name\":\"Old\",\"host\":\"example.test\",\"port\":22,\"path\":\"/\",\"username\":\"user\"}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(SFTPProfile.self, from: old).authenticationType, .password)
    }

    func testLegacyOpenSSHHostKeysKeepExactBlobAndFingerprint() throws {
        let server = try serverFixture()
        let text = try String(contentsOf: server.hostKeyURL.appendingPathExtension("pub"), encoding: .utf8)
        let legacy = try SFTPHostKey(openSSHPublicKey: text)
        XCTAssertEqual(legacy, server.hostKey)
        XCTAssertEqual(try SFTPHostKey(openSSHPublicKey: String(openSSHPublicKey: legacy)), legacy)
        let digest = Data(SHA256.hash(data: legacy.wireData)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(SFTPConnectionService.fingerprint(of: legacy), "SHA256:" + digest)
        XCTAssertThrowsError(try SFTPHostKey(openSSHPublicKey: "ssh-rsa " + legacy.wireData.base64EncodedString()))
    }

    func testUnknownAndChangedHostKeysAreRejectedBeforeAuthentication() async throws {
        let server = try serverFixture()
        let observed = try await SFTPConnectionService.observeHostKey(host: "127.0.0.1", port: server.port)
        XCTAssertEqual(observed, server.hostKey)
        let service = SFTPConnectionService(quarantine: .test)
        do {
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                       password: "wrong", trustedHostKey: syntheticHostKey())
            XCTFail("A different key must fail before password authentication")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .hostKeyNotCaptured) }
        let oldKey = server.hostKey
        try server.replaceHostKey()
        do {
            try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                       password: "wrong", trustedHostKey: oldKey)
            XCTFail("A changed key must fail")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .hostKeyNotCaptured) }
        XCTAssertFalse(server.diagnostics.contains("Failed password"), "Host probing and rejected keys must not send credentials")
    }

    @MainActor
    func testLegacyECDSAKeyIsSelectedOnMultiKeyServerAndAuthFailureIsNotKeyChange() async throws {
        let server = try serverFixture()
        let ecdsa = try SFTPHostKey(openSSHPublicKey: String(contentsOf: server.directory.appendingPathComponent("host-ecdsa.pub"), encoding: .utf8))
        let service = SFTPConnectionService(quarantine: .test)
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
            credential: .privateKey(Data(contentsOf: server.userKey), passphrase: nil), trustedHostKey: ecdsa)
        await service.disconnect()
        let (manager, secrets) = managerFixture()
        try configure(manager, for: server)
        let id = try XCTUnwrap(manager.draft.id)
        try secrets.write(String(openSSHPublicKey: ecdsa), kind: "hostkey", profileID: id)
        manager.draft.authenticationType = .password
        manager.draft.password = "wrong-synthetic"
        manager.connect()
        try await awaitState(of: manager, description: "ECDSA auth failure") { !manager.isConnecting }
        XCTAssertNil(manager.changedKeyFingerprints)
        XCTAssertNotNil(manager.connectionErrorDetail)
        XCTAssertEqual(try secrets.read("hostkey", profileID: id), String(openSSHPublicKey: ecdsa))
        manager.cancel()
    }

    func testUploadCollisionDoesNotChangeExistingRemoteFile() async throws {
        let server = try serverFixture()
        let source = server.local.appendingPathComponent("collision.txt")
        let target = server.remote.appendingPathComponent("collision.txt")
        try Data("new bytes".utf8).write(to: source)
        let original = Data("existing bytes must survive".utf8)
        try original.write(to: target)
        let service = try await connect(server)
        do { try await service.upload(localFile: source, toDirectory: server.remote.path); XCTFail("EXCL must reject collision") }
        catch { XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists) }
        XCTAssertEqual(try Data(contentsOf: target), original)
        _ = try await service.list(directory: server.remote.path)
        await service.disconnect()
    }

    func testConcurrentUploadsExclusivelyCreateExactlyOneWinner() async throws {
        let server = try serverFixture()
        let first = try await connect(server)
        let second = try await connect(server)
        let sourceA = server.local.appendingPathComponent("a")
        let sourceB = server.local.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: sourceA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: sourceB, withIntermediateDirectories: false)
        let a = sourceA.appendingPathComponent("race.bin"), b = sourceB.appendingPathComponent("race.bin")
        let bytesA = Data(repeating: 0x41, count: 131_073), bytesB = Data(repeating: 0x42, count: 262_145)
        try bytesA.write(to: a); try bytesB.write(to: b)
        let taskA = Task { () -> Bool in
            do { try await first.upload(localFile: a, toDirectory: server.remote.path); return true }
            catch { XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists); return false }
        }
        let taskB = Task { () -> Bool in
            do { try await second.upload(localFile: b, toDirectory: server.remote.path); return true }
            catch { XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists); return false }
        }
        let wonA = await taskA.value, wonB = await taskB.value
        XCTAssertNotEqual(wonA, wonB)
        XCTAssertEqual(try Data(contentsOf: server.remote.appendingPathComponent("race.bin")), wonA ? bytesA : bytesB)
        await first.disconnect(); await second.disconnect()
    }

    func testUploadDoesNotFollowExistingRemoteSymlink() async throws {
        let server = try serverFixture()
        let source = server.local.appendingPathComponent("link.txt")
        let victim = server.remote.appendingPathComponent("victim.txt")
        try Data("new".utf8).write(to: source)
        try Data("untouched".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(atPath: server.remote.appendingPathComponent("link.txt").path, withDestinationPath: victim.path)
        let service = try await connect(server)
        do { try await service.upload(localFile: source, toDirectory: server.remote.path); XCTFail("EXCL must reject symlink") }
        catch { XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists) }
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "untouched")
        await service.disconnect()
    }

    /// The caller is cancelled at once. While the server stays stopped the drain cannot finish:
    /// the session closes after its bound (#217). When the server answers in time, the drain
    /// finishes the partial file and the session stays. Neither unlinks anything (#44).
    func testCancelledUploadPreservesPartialAndReplacementWithoutUnlinking() async throws {
        for serverAnswersAgain in [false, true] {
            let server = try serverFixture()
            let service = try await connect(server)
            let disconnected = SFTPOperationFlag()
            await service.setDisconnectionHandler { disconnected.set() }
            let source = server.local.appendingPathComponent("partial.bin")
            XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: nil))
            let handle = try FileHandle(forWritingTo: source)
            try handle.truncate(atOffset: 256 * 1024 * 1024)
            try handle.close()
            let target = server.remote.appendingPathComponent(source.lastPathComponent)
            let task = Task { try await service.upload(localFile: source, toDirectory: server.remote.path) }
            try await awaitDirectoryCondition(at: server.remote, description: "partial SFTP upload target exists") {
                FileManager.default.fileExists(atPath: target.path)
            }
            server.pauseChildren()
            let saved = server.remote.appendingPathComponent("partial-saved.bin")
            try FileManager.default.moveItem(at: target, to: saved)
            let replacement = Data("unrelated replacement".utf8)
            try replacement.write(to: target)
            task.cancel()
            let cancelled = ContinuousClock.now
            do { try await task.value; XCTFail("An interrupted upload must fail") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1), "The caller is cancelled at once")
            if serverAnswersAgain {
                server.resumeChildren()
                let entries = try await service.list(directory: server.remote.path)
                XCTAssertTrue(entries.contains { $0.name == saved.lastPathComponent })
                XCTAssertFalse(disconnected.value)
            } else {
                let deadline = ContinuousClock.now + .seconds(10)
                while !disconnected.value, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertTrue(disconnected.value, "The session closes within the drain bound")
                server.resumeChildren()
            }
            let connected = await service.isConnected
            XCTAssertEqual(connected, serverAnswersAgain)
            XCTAssertEqual(try Data(contentsOf: target), replacement)
            XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
            let size = try FileManager.default.attributesOfItem(atPath: saved.path)[.size] as? NSNumber
            XCTAssertLessThan(size?.intValue ?? Int.max, 256 * 1024 * 1024)
            await service.disconnect()
            server.stop()
        }
    }

    func testCancelledDownloadRemovesStagingAndDoesNotPublishTarget() async throws {
        let server = try serverFixture()
        let service = try await connect(server)
        server.pauseChildren()
        let destination = server.local.appendingPathComponent("cancelled.txt")
        let task = Task { try await service.download(remotePath: server.remote.appendingPathComponent("seed.txt").path, to: destination) }
        try await awaitDirectoryCondition(at: server.local, description: "SFTP download staging file created") {
            (try? FileManager.default.contentsOfDirectory(atPath: server.local.path).isEmpty) == false
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must fail") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: server.local.path).isEmpty)
        server.resumeChildren()
        await service.disconnect()
    }

    func testHandshakeTimeoutAndCancellationAreBounded() async throws {
        let listener = try StalledSSHListener()
        defer { listener.stop() }
        let service = SFTPConnectionService(quarantine: .test, timeoutMilliseconds: 200)
        let start = Date()
        do {
            try await service.connect(host: "127.0.0.1", port: listener.port, username: "fixture", password: "synthetic",
                                       trustedHostKey: syntheticHostKey())
            XCTFail("A stalled handshake must time out")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let task = Task { try await SFTPConnectionService.observeHostKey(host: "127.0.0.1", port: listener.port) }
        try await listener.waitUntilAcceptCount(2, timeout: 2)
        task.cancel()
        let cancelled = Date()
        do { _ = try await task.value; XCTFail("Probe must cancel") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 2)
    }

    func testSFTPRemoteMutationsRequireAConnection() async throws {
        let service = SFTPConnectionService(quarantine: .test)
        for action in 0..<3 {
            do {
                switch action {
                case 0: try await service.createDirectory(at: "/", named: "new")
                case 1: try await service.move(itemAt: "/x", toDirectory: "/", named: "y")
                default: try await service.deleteFile(at: "/x")
                }
                XCTFail("Mutations require a connection")
            } catch { XCTAssertEqual(error as? SFTPConnectionError, .notConnected) }
        }
    }

    @MainActor
    func testAppModelEnablesSFTPMutationsAndKeepsLocalRenameAvailable() async throws {
        let server = try serverFixture()
        let service = try await connect(server)
        let defaults = isolatedDefaults()
        let model = AppModel(userDefaults: defaults)
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: server.remote.path)
        model.leftPanel.attachSFTP(service: service, location: location)
        model.rightPanel.attachSFTP(service: service, location: location)
        try await awaitObservation(description: "both panels finished SFTP load") {
            !model.leftPanel.isLoading && !model.rightPanel.isLoading
        }
        let entry = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "seed.txt" })
        model.leftPanel.selection = [entry.id]
        XCTAssertTrue(model.canCreateDirectoryInActivePanel)
        XCTAssertTrue(model.canDeleteActiveSelection)
        XCTAssertTrue(model.canRenameActiveSelection)
        XCTAssertFalse(model.canMoveSelection)
        XCTAssertEqual(try String(contentsOf: server.remote.appendingPathComponent("seed.txt"), encoding: .utf8), "seed")
        try Data("local".utf8).write(to: server.local.appendingPathComponent("local.txt"))
        model.leftPanel.detachRemote(); model.leftPanel.navigate(to: server.local)
        try await awaitState(of: model.leftPanel, description: "left panel local load") { !model.leftPanel.isLoading }
        let local = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "local.txt" })
        model.leftPanel.selection = [local.id]; model.openSingleRenameSheet()
        XCTAssertTrue(model.showSingleRenameSheet)
        await service.disconnect()
    }

    @MainActor
    func testInterruptedPanelReconnectsInPlaceAndQueueContinues() async throws {
        for scenario in ["file", "tree", "outage"] {
            let server = try serverFixture()
            defer { server.stop() }
            let root = scenario == "file" ? server.remote : server.remote.appendingPathComponent("tree")
            if root != server.remote {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                try Data("first tree child".utf8).write(to: root.appendingPathComponent("a.txt"))
            }
            let large = root.appendingPathComponent("z-large.bin")
            FileManager.default.createFile(atPath: large.path, contents: nil)
            let payload = try FileHandle(forWritingTo: large)
            try payload.truncate(atOffset: 512 * 1024 * 1024)
            try payload.close()
            let sentinel = server.local.appendingPathComponent("existing.txt")
            try Data("preserve existing".utf8).write(to: sentinel)
            let localSource = server.local.appendingPathComponent("queued-local.txt")
            try Data("independent queue item".utf8).write(to: localSource)
            let localTarget = server.local.appendingPathComponent("local-target")
            try FileManager.default.createDirectory(at: localTarget, withIntermediateDirectories: false)
            let defaults = isolatedDefaults()
            // This regression starts transfers immediately to exercise interruption/reconnect.
            defaults.set(false, forKey: "confirmCopyAndMove")
            let secrets = FakeSFTPProfileSecrets()
            let model = AppModel(userDefaults: defaults, sftpSecrets: secrets)
            model.sftpManager.serviceFactory = { SFTPConnectionService(quarantine: .test) }
            model.leftPanel.navigate(to: server.local)
            model.rightPanel.navigate(to: server.local)
            try await awaitObservation(description: "\(scenario): initial local panel loads") {
                !model.leftPanel.isLoading && !model.rightPanel.isLoading
            }
            try configure(model.sftpManager, for: server)
            try secrets.write(String(openSSHPublicKey: server.hostKey), kind: "hostkey", profileID: XCTUnwrap(model.sftpManager.draft.id))
            model.openSFTPManager()
            model.sftpManager.connect()
            try await awaitState(of: model.leftPanel, description: "\(scenario): initial connection") {
                model.leftPanel.isSFTPConnected && !model.leftPanel.isLoading
            }
            let previous = try XCTUnwrap(model.leftPanel.sftpServiceHandle)
            let logins = try await server.settledLoginCount()
            let selectedName = scenario == "file" ? large.lastPathComponent : root.lastPathComponent
            let selected = try XCTUnwrap(model.leftPanel.entries.first { $0.name == selectedName })
            model.leftPanel.selection = [selected.id]
            model.copyRemoteSelection()
            let next = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "seed.txt" })
            model.leftPanel.selection = [next.id]
            model.copyRemoteSelection()
            model.queuedFileOperations.append(QueuedFileOperation(kind: .copy, sources: [localSource], targetDirectory: localTarget))
            try await awaitState(of: model, description: "\(scenario): intermediate bytes") {
                let bytes = model.mutationState?.progress.completedBytes ?? 0
                return bytes > 128 * 1024 && bytes < 512 * 1024 * 1024
            }
            if scenario == "outage" { server.interrupt() }
            else { model.cancelFileOperation() }
            try await awaitObservation(description: "\(scenario): queue drained", timeout: 10) {
                model.mutationState == nil && model.queuedFileOperations.isEmpty && !model.leftPanel.isLoading
            }
            let cancelled = scenario != "outage"
            // #217: a cancelled transfer closes its remote file and keeps the session, so the queued
            // SFTP item still runs on it. Only the outage fails it.
            XCTAssertEqual(model.completedTransfers.map(\.outcome), cancelled ? [.cancelled, .completed, .completed] : [.failed, .failed, .completed], scenario)
            XCTAssertFalse(model.isFileOperationQueuePaused)
            XCTAssertFalse(FileManager.default.fileExists(atPath: server.local.appendingPathComponent(selectedName).path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: server.local.path).contains { $0.hasPrefix(".RangeCommander") })
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("preserve existing".utf8))
            XCTAssertEqual(try Data(contentsOf: localTarget.appendingPathComponent(localSource.lastPathComponent)), Data("independent queue item".utf8))
            if cancelled {
                XCTAssertTrue(model.leftPanel.isSFTPConnected, scenario)
                XCTAssertTrue(model.leftPanel.sftpServiceHandle === previous, scenario)
                let connected = await previous.isConnected
                XCTAssertTrue(connected, scenario)
                XCTAssertNil(model.leftPanel.loadError, scenario)
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: server.local.appendingPathComponent("seed.txt"))),
                               SHA256.hash(data: try Data(contentsOf: server.remote.appendingPathComponent("seed.txt"))), scenario)
                // The panel lists the folder again on the same session, without a new login.
                model.leftPanel.load()
                try await awaitState(of: model.leftPanel, description: "\(scenario): listing after cancel") { !model.leftPanel.isLoading }
                XCTAssertNil(model.leftPanel.loadError, scenario)
                XCTAssertTrue(model.leftPanel.entries.contains { $0.name == "seed.txt" }, scenario)
                XCTAssertEqual(server.loginCount, logins, "No new login: \(scenario)")
                model.disconnectSFTP(from: .left)
                XCTAssertEqual(model.leftPanel.directory.standardizedFileURL, server.local.standardizedFileURL)
                continue
            }
            XCTAssertFalse(model.leftPanel.isSFTPConnected)
            let connected = await previous.isConnected
            XCTAssertFalse(connected)
            XCTAssertEqual(model.leftPanel.loadError, SFTPConnectionError.notConnected.localizedDescription)
            XCTAssertNotNil(model.leftPanel.sftpRemoteLocation, "Keep the remote panel available for reconnect")
            try server.restart()
            model.openSFTPManager()
            model.sftpManager.connect() // One Connect, without leaving the remote panel.
            try await awaitState(of: model.leftPanel, description: "\(scenario): reconnect") {
                model.leftPanel.isSFTPConnected && model.leftPanel.sftpServiceHandle !== previous && !model.leftPanel.isLoading
            }
            XCTAssertFalse(model.showSFTPManagerSheet)
            XCTAssertFalse(model.sftpManager.showTrustConfirmation, "Reuse the existing host-key pin")
            let recovered = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "seed.txt" })
            model.leftPanel.selection = [recovered.id]
            model.copyRemoteSelection()
            try await awaitState(of: model, description: "\(scenario): post-reconnect transfer") { model.mutationState == nil }
            XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: server.local.appendingPathComponent("seed.txt"))),
                           SHA256.hash(data: try Data(contentsOf: server.remote.appendingPathComponent("seed.txt"))))
            model.disconnectSFTP(from: .left)
            XCTAssertEqual(model.leftPanel.directory.standardizedFileURL, server.local.standardizedFileURL)
        }
    }

    func testSFTPErrorPathsCloseRemoteHandlesAndKeepSessionUsable() throws {
        let server = try serverFixture()
        let payload = Data("remote payload for handle cleanup".utf8)
        let remoteFile = server.remote.appendingPathComponent("cleanup-target.txt")
        try payload.write(to: remoteFile)

        let conn = try XCTUnwrap(rc_sftp_create())
        defer { rc_sftp_destroy(conn) }
        let op = try XCTUnwrap(rc_sftp_operation_create(5_000))
        defer { rc_sftp_operation_destroy(op) }

        let connectStatus = server.hostKey.wireData.withUnsafeBytes { keyBytes in
            "range-commander-synthetic-password".withCString { password in
                rc_sftp_connect(conn, "127.0.0.1", Int32(server.port), server.username,
                                password, strlen(password), nil, 0, nil,
                                keyBytes.baseAddress, keyBytes.count, op)
            }
        }
        XCTAssertEqual(connectStatus, 0)

        // Download with an invalid local fd fails on write() after opening the remote handle.
        var downloadedBytes: UInt64 = 0
        rc_sftp_operation_begin(op)
        let downloadStatus = rc_sftp_download(conn, remoteFile.path, -1, &downloadedBytes, op)
        XCTAssertEqual(downloadStatus, Int32(RC_SFTP_LOCAL_WRITE))
        XCTAssertEqual(rc_sftp_operation_local_error(op), EBADF)

        var afterWrite = RCSftpListing()
        defer { rc_sftp_listing_destroy(&afterWrite) }
        rc_sftp_operation_begin(op)
        XCTAssertEqual(rc_sftp_list(conn, server.remote.path, &afterWrite, op), 0)
        XCTAssertGreaterThanOrEqual(afterWrite.count, 1)

        // Upload with a write-only regular file fd fails on read() after opening the remote handle.
        let localFile = server.local.appendingPathComponent("write-only.txt")
        FileManager.default.createFile(atPath: localFile.path, contents: Data("abc".utf8))
        let writeOnlyFd = Darwin.open(localFile.path, O_WRONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(writeOnlyFd, 0)
        defer { if writeOnlyFd >= 0 { _ = Darwin.close(writeOnlyFd) } }
        let uploadRemote = server.remote.appendingPathComponent("aborted-upload.txt")
        rc_sftp_operation_begin(op)
        let uploadStatus = rc_sftp_upload(conn, uploadRemote.path, writeOnlyFd, nil, op)
        XCTAssertEqual(uploadStatus, Int32(RC_SFTP_LOCAL_READ))
        XCTAssertEqual(rc_sftp_operation_local_error(op), EBADF)

        // Session remains usable and can still list and download cleanly.
        var listing = RCSftpListing()
        defer { rc_sftp_listing_destroy(&listing) }
        rc_sftp_operation_begin(op)
        XCTAssertEqual(rc_sftp_list(conn, server.remote.path, &listing, op), 0)
        XCTAssertGreaterThanOrEqual(listing.count, 1)

        let destURL = server.local.appendingPathComponent("verified-download.txt")
        FileManager.default.createFile(atPath: destURL.path, contents: Data())
        let destFd = Darwin.open(destURL.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(destFd, 0)
        defer { if destFd >= 0 { _ = Darwin.close(destFd) } }
        rc_sftp_operation_begin(op)
        XCTAssertEqual(rc_sftp_download(conn, remoteFile.path, destFd, &downloadedBytes, op), 0)
        XCTAssertEqual(downloadedBytes, UInt64(payload.count))
    }

    @MainActor
    func testUnsavedDraftRetainsStableUUIDAcrossTrustAndConnectAndSaveProfile() async throws {
        let server = try serverFixture()
        let (manager, secrets) = managerFixture()
        manager.draft.name = "Unsaved Loopback"
        manager.draft.host = "127.0.0.1"
        manager.draft.port = String(server.port)
        manager.draft.username = server.username
        manager.draft.path = server.remote.path
        manager.draft.authenticationType = .privateKey
        manager.draft.privateKeyData = try Data(contentsOf: server.userKey)
        manager.draft.privateKeyFileName = "temporary-test-key"
        manager.draft.privateKeyPassphrase = server.passphrase ?? ""
        XCTAssertNil(manager.draft.id)

        var connected = false
        manager.onConnected = { _, _ in connected = true }
        manager.connect()
        try await awaitState(of: manager, description: "unsaved draft trust confirmation") { manager.showTrustConfirmation }

        manager.trustAndConnect()
        let pinnedID = try XCTUnwrap(manager.draft.id)
        try await awaitState(of: manager, description: "unsaved draft connect") { connected || (!manager.isConnecting && manager.statusMessage != nil) }
        XCTAssertTrue(connected, manager.statusMessage ?? "No connection")
        XCTAssertEqual(try secrets.read("hostkey", profileID: pinnedID), String(openSSHPublicKey: server.hostKey))

        XCTAssertTrue(manager.saveProfile())
        XCTAssertEqual(manager.draft.id, pinnedID)
        XCTAssertEqual(manager.selectedProfileID, pinnedID)
        XCTAssertEqual(manager.profiles.first?.id, pinnedID)
        XCTAssertEqual(try secrets.read("hostkey", profileID: pinnedID), String(openSSHPublicKey: server.hostKey))
        manager.cancel()
    }

    @MainActor
    func testDeleteProfileAndNewProfileRemoveSavedSecretsAndResetDraft() throws {
        let defaults = isolatedDefaults()
        let store = SFTPProfileStore(defaults: defaults)
        let secrets = FakeSFTPProfileSecrets()
        let manager = SFTPConnectionManagerModel(profilesStore: store, secrets: secrets)

        manager.draft.name = "First"
        manager.draft.host = "first.example.test"
        manager.draft.username = "alice"
        manager.draft.authenticationType = .password
        manager.draft.password = "pw-1"
        XCTAssertTrue(manager.saveProfile())
        let firstID = try XCTUnwrap(manager.draft.id)
        try secrets.write("ssh-ed25519 AAAAfirst", kind: "hostkey", profileID: firstID)

        manager.newProfile()
        XCTAssertNil(manager.selectedProfileID)
        XCTAssertEqual(manager.draft, SFTPProfileDraft())

        let tempKeyDir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SFTPDeleteTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempKeyDir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempKeyDir) }
        let keyURL = tempKeyDir.appendingPathComponent("id_ed25519")
        try SFTPTestServer.generateKey(at: keyURL, type: "ed25519", passphrase: "secret")
        manager.importPrivateKey(from: keyURL)
        manager.draft.name = "Second"
        manager.draft.host = "second.example.test"
        manager.draft.username = "bob"
        manager.draft.privateKeyPassphrase = "secret"
        XCTAssertTrue(manager.saveProfile())
        let secondID = try XCTUnwrap(manager.draft.id)
        try secrets.write("ssh-ed25519 AAAAsecond", kind: "hostkey", profileID: secondID)

        manager.deleteProfile(secondID)
        XCTAssertEqual(manager.profiles.map(\.id), [firstID])
        XCTAssertEqual(store.load().map(\.id), [firstID])
        XCTAssertEqual(manager.selectedProfileID, firstID)
        for kind in ["password", "privateKey", "privateKeyPassphrase", "hostkey"] {
            XCTAssertNil(try secrets.read(kind, profileID: secondID))
        }

        manager.deleteProfile(firstID)
        XCTAssertTrue(manager.profiles.isEmpty)
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertNil(manager.selectedProfileID)
        XCTAssertEqual(manager.draft, SFTPProfileDraft())
        for kind in ["password", "privateKey", "privateKeyPassphrase", "hostkey"] {
            XCTAssertNil(try secrets.read(kind, profileID: firstID))
        }
    }

    @MainActor
    func testAuthAndTimeoutErrorsDoNotProbeObserveHostKey() async throws {
        let server = try serverFixture()
        for expectedError in [SFTPConnectionError.authenticationFailed, SFTPConnectionError.timedOut] {
            let secrets = FakeSFTPProfileSecrets()
            let manager = SFTPConnectionManagerModel(
                profilesStore: SFTPProfileStore(defaults: isolatedDefaults()),
                secrets: secrets,
                connectService: { _, _, _, _ in throw expectedError }
            )
            let id = UUID()
            manager.draft.id = id
            manager.draft.name = "Pinned"
            manager.draft.host = "127.0.0.1"
            manager.draft.port = String(server.port)
            manager.draft.username = server.username
            manager.draft.password = "pw"
            // Pin a different key so any unexpected observeHostKey call would flag a key change.
            try secrets.write(String(openSSHPublicKey: syntheticHostKey()), kind: "hostkey", profileID: id)

            manager.connect()
            try await awaitState(of: manager, description: "auth/timeout error state") { !manager.isConnecting }
            XCTAssertNil(manager.changedKeyFingerprints)
            XCTAssertEqual(manager.connectionErrorDetail, expectedError.localizedDescription)
            manager.cancel()
        }
    }

    @MainActor
    func testClearTransientSecretsClearsDraftAndPendingState() throws {
        let (manager, _) = managerFixture()
        manager.draft.name = "Work"
        manager.draft.host = "sftp.example.test"
        manager.draft.username = "user"
        manager.draft.password = "secret-password"
        manager.draft.privateKeyData = Data("private-key-bytes".utf8)
        manager.draft.privateKeyPassphrase = "secret-passphrase"

        manager.clearTransientSecrets()

        XCTAssertEqual(manager.draft.password, "")
        XCTAssertNil(manager.draft.privateKeyData)
        XCTAssertEqual(manager.draft.privateKeyPassphrase, "")
        XCTAssertEqual(manager.draft.name, "Work")
        XCTAssertEqual(manager.draft.host, "sftp.example.test")
        XCTAssertFalse(manager.showTrustConfirmation)
        XCTAssertNil(manager.changedKeyFingerprints)
        XCTAssertNil(manager.statusMessage)
    }

    // MARK: - #182: sorting, live filter, unusable names

    @MainActor
    func testSFTPPanelSortsLoadedEntriesForEveryColumnWithoutListingAgain() async throws {
        let server = try serverFixture()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Name, size, extension and date orders all differ.
        for (name, size, age) in [("b.zip", 300, 3_000.0), ("a.txt", 20, 2_000.0), ("c.md", 100, 1_000.0)] {
            let url = server.remote.appendingPathComponent(name)
            try Data(repeating: 0x61, count: size).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        try FileManager.default.createDirectory(at: server.remote.appendingPathComponent("folder"), withIntermediateDirectories: false)
        let service = try await connect(server)
        let panel = try await attachedSFTPPanel(service, server)
        XCTAssertNil(panel.loadError)
        let queued = SFTPOperationFlag()
        await service.setOperationQueuedObserverForTesting { queued.set() }

        for key in FileSortKey.allCases {
            for ascending in [true, false] {
                panel.setSortOrder(for: key, ascending: ascending)
                XCTAssertFalse(panel.isLoading, "\(key) must re-sort the loaded entries")
                let expected = FileEntrySorting.sorted(panel.entries, by: FileSortOrder(key: key, ascending: ascending))
                XCTAssertEqual(panel.entries.map(\.name), expected.map(\.name), "\(key) ascending: \(ascending)")
            }
        }
        panel.setSortOrder(for: .size, ascending: false)
        XCTAssertEqual(panel.entries.filter { !$0.isDirectory }.map(\.name), ["b.zip", "c.md", "a.txt", "seed.txt"])
        panel.setSortOrder(for: .modified, ascending: true)
        XCTAssertEqual(panel.entries.filter { !$0.isDirectory }.map(\.name), ["b.zip", "a.txt", "c.md", "seed.txt"])
        try await awaitState(of: panel, description: "no listing in flight") { !panel.isLoading }
        XCTAssertFalse(queued.value, "Sorting must not read the server directory again")
    }

    @MainActor
    func testSFTPNavigationToAnotherFolderClosesTheLiveFilter() async throws {
        let server = try serverFixture()
        try FileManager.default.createDirectory(at: server.remote.appendingPathComponent("sub"), withIntermediateDirectories: false)
        let service = try await connect(server)
        let panel = try await attachedSFTPPanel(service, server)
        let sub = try XCTUnwrap(panel.entries.first { $0.name == "sub" })
        panel.openQuickSearch()
        panel.quickSearchQuery = "su"
        XCTAssertTrue(panel.isLiveFilterActive)

        panel.navigate(to: sub.url)
        try await awaitState(of: panel, description: "SFTP subfolder") { !panel.isLoading && panel.directory.path.hasSuffix("/sub") }
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.quickSearchQuery, "")
        XCTAssertFalse(panel.isLiveFilterActive)
    }

    @MainActor
    func testSFTPPanelListsEveryOtherEntryWhenOneNameIsUnsafe() async throws {
        let server = try serverFixture()
        try Data("bell".utf8).write(to: server.remote.appendingPathComponent("bad\u{7}name.txt"))
        try Data("good".utf8).write(to: server.remote.appendingPathComponent("good.txt"))
        let service = try await connect(server)
        let panel = try await attachedSFTPPanel(service, server)

        XCTAssertNil(panel.loadError)
        XCTAssertEqual(Set(panel.entries.map(\.name)), ["good.txt", "seed.txt"])
        XCTAssertEqual(panel.skippedRemoteEntryCount, 1)
        XCTAssertEqual(panel.remoteSkippedNotice, L10n.string("status.skippedRemoteItems", 1))
        // The valid sibling is still an exact target.
        let downloaded = server.local.appendingPathComponent("good-copy.txt")
        _ = try await service.download(remotePath: server.remote.appendingPathComponent("good.txt").path, to: downloaded)
        XCTAssertEqual(try Data(contentsOf: downloaded), Data("good".utf8))
    }

    /// The server drops a client that leaves its keep-alive requests unanswered for about
    /// two seconds. An idle session answers them and stays usable (#216).
    func testIdleSessionSurvivesServerIdleLimit() async throws {
        let server = try serverFixture(extraConfig: ["ClientAliveInterval 1", "ClientAliveCountMax 1"])
        let service = try await connect(server, keepAliveInterval: .milliseconds(300))
        let disconnected = SFTPOperationFlag()
        await service.setDisconnectionHandler { disconnected.set() }
        _ = try await service.list(directory: server.remote.path)
        try await Task.sleep(for: .seconds(3.5))
        XCTAssertFalse(disconnected.value, "The server dropped the idle session: " + server.diagnostics)
        let entries = try await service.list(directory: server.remote.path)
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
        let runs = await service.keepAliveStateForTesting.runs
        XCTAssertGreaterThan(runs, 0)
    }

    /// A keep-alive finds a session whose server went away and reports it without any request.
    func testKeepAliveShowsDeadSessionWithoutARequest() async throws {
        let server = try serverFixture()
        let service = try await connect(server, keepAliveInterval: .milliseconds(300))
        let disconnected = expectation(description: "onDisconnected")
        disconnected.assertForOverFulfill = false // The teardown disconnects again.
        await service.setDisconnectionHandler { disconnected.fulfill() }
        server.interrupt()
        await fulfillment(of: [disconnected], timeout: 3)
        let connected = await service.isConnected
        XCTAssertFalse(connected)
        let scheduled = await service.keepAliveStateForTesting.scheduled
        XCTAssertFalse(scheduled)
    }

    /// No keep-alive exists without a session, and none outlives `disconnect()` or the service.
    func testKeepAliveExistsOnlyWhileConnected() async throws {
        let server = try serverFixture()
        let idle = SFTPConnectionService(quarantine: .test, keepAliveInterval: .milliseconds(100))
        try await Task.sleep(for: .milliseconds(500))
        let idleState = await idle.keepAliveStateForTesting
        XCTAssertEqual(idleState.runs, 0)
        XCTAssertFalse(idleState.scheduled)

        let service = try await connect(server, keepAliveInterval: .milliseconds(200))
        try await awaitKeepAliveRuns(of: service, atLeast: 2)
        await service.disconnect()
        let stopped = await service.keepAliveStateForTesting
        XCTAssertFalse(stopped.scheduled)
        try await Task.sleep(for: .milliseconds(800))
        let later = await service.keepAliveStateForTesting.runs
        XCTAssertEqual(later, stopped.runs)

        // A released connected service is not kept alive by its keep-alive task.
        var released: SFTPConnectionService? = SFTPConnectionService(quarantine: .test, keepAliveInterval: .milliseconds(200))
        try await released?.connect(host: "127.0.0.1", port: server.port, username: server.username,
            credential: .privateKey(Data(contentsOf: server.userKey), passphrase: server.passphrase),
            trustedHostKey: server.hostKey, rootPath: server.remote.path)
        try await awaitKeepAliveRuns(of: XCTUnwrap(released), atLeast: 1)
        weak var weakService = released
        released = nil
        let deadline = ContinuousClock.now + .seconds(2)
        while weakService != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(weakService)
    }

    /// A keep-alive waits on the request queue behind a running request and never overlaps it.
    func testKeepAliveNeverRunsDuringARequest() async throws {
        let server = try serverFixture()
        let service = try await connect(server, keepAliveInterval: .milliseconds(200))
        try await awaitKeepAliveRuns(of: service, atLeast: 1)
        server.pauseChildren()
        let request = Task { try await service.list(directory: server.remote.path) }
        // Any keep-alive that began before the request has finished by now.
        try await Task.sleep(for: .milliseconds(500))
        let before = await service.keepAliveStateForTesting.runs
        try await Task.sleep(for: .milliseconds(1_200))
        let during = await service.keepAliveStateForTesting.runs
        XCTAssertEqual(during, before, "A keep-alive ran while the request waited for the server")
        server.resumeChildren()
        let entries = try await request.value
        XCTAssertTrue(entries.contains { $0.name == "seed.txt" })
        try await awaitKeepAliveRuns(of: service, atLeast: before + 1)
        let connected = await service.isConnected
        XCTAssertTrue(connected)
    }

    /// Closing an SFTP tab ends its session, and with it the keep-alive (#216).
    @MainActor
    func testClosingSFTPTabDisconnectsItsSession() async throws {
        let server = try serverFixture()
        let service = try await connect(server, keepAliveInterval: .milliseconds(200))
        let model = AppModel(userDefaults: isolatedDefaults())
        let tab = model.leftPanel
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: server.remote.path)
        tab.attachSFTP(service: service, location: location)
        try await awaitState(of: tab, description: "SFTP listing") { !tab.isLoading }
        XCTAssertTrue(model.closeTab(tab, in: .left))
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.isConnected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let connected = await service.isConnected
        XCTAssertFalse(connected)
        let scheduled = await service.keepAliveStateForTesting.scheduled
        XCTAssertFalse(scheduled)
    }

    private func awaitKeepAliveRuns(of service: SFTPConnectionService, atLeast count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await service.keepAliveStateForTesting.runs < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let runs = await service.keepAliveStateForTesting.runs
        XCTAssertGreaterThanOrEqual(runs, count, "keep-alive runs")
    }

    @MainActor
    private func attachedSFTPPanel(_ service: SFTPConnectionService, _ server: SFTPTestServer) async throws -> PanelModel {
        let panel = PanelModel(directory: server.local)
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: server.remote.path)
        panel.attachSFTP(service: service, location: location)
        try await awaitState(of: panel, description: "SFTP listing") { !panel.isLoading }
        return panel
    }

    private func serverFixture(passphrase: String? = nil, keyType: String = "ed25519", cipher: String? = nil,
                               extraConfig: [String] = []) throws -> SFTPTestServer {
        let server = try SFTPTestServer(passphrase: passphrase, keyType: keyType, cipher: cipher, extraConfig: extraConfig)
        addTeardownBlock { server.stop() }
        return server
    }

    private func connect(_ server: SFTPTestServer, keepAliveInterval: Duration = .seconds(30)) async throws -> SFTPConnectionService {
        let service = SFTPConnectionService(quarantine: .test, keepAliveInterval: keepAliveInterval)
        addTeardownBlock { await service.disconnect() }
        try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
            credential: .privateKey(Data(contentsOf: server.userKey), passphrase: server.passphrase),
            trustedHostKey: server.hostKey, rootPath: server.remote.path)
        return service
    }

    @MainActor private func managerFixture() -> (SFTPConnectionManagerModel, FakeSFTPProfileSecrets) {
        let secrets = FakeSFTPProfileSecrets()
        let manager = SFTPConnectionManagerModel(profilesStore: SFTPProfileStore(defaults: isolatedDefaults()), secrets: secrets)
        manager.serviceFactory = { SFTPConnectionService(quarantine: .test) }
        return (manager, secrets)
    }

    @MainActor private func configure(_ manager: SFTPConnectionManagerModel, for server: SFTPTestServer) throws {
        manager.draft.name = "Loopback"; manager.draft.host = "127.0.0.1"; manager.draft.port = String(server.port)
        manager.draft.username = server.username; manager.draft.path = server.remote.path
        manager.draft.authenticationType = .privateKey
        manager.draft.privateKeyData = try Data(contentsOf: server.userKey)
        manager.draft.privateKeyFileName = "temporary-test-key"
        manager.draft.privateKeyPassphrase = server.passphrase ?? ""
        XCTAssertTrue(manager.saveProfile())
    }

    private func isolatedDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        return defaults
    }
    private func awaitDirectoryCondition(
        at directory: URL,
        description: String,
        timeout: TimeInterval = 5,
        condition: @escaping @Sendable () -> Bool
    ) async throws {
        if condition() { return }
        let fd = Darwin.open(directory.path, O_EVTONLY)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let ready = expectation(description: description)
        let lock = NSLock()
        var fulfilled = false
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename],
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        let check = {
            guard condition() else { return }
            lock.lock()
            let shouldFulfill = !fulfilled
            fulfilled = true
            lock.unlock()
            if shouldFulfill {
                source.cancel()
                ready.fulfill()
            }
        }
        source.setEventHandler { check() }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        check()
        defer { source.cancel() }
        await fulfillment(of: [ready], timeout: timeout)
    }
}

private func syntheticHostKey() throws -> SFTPHostKey {
    let bytes = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    return try SFTPHostKey(wireData: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + bytes)
}

@MainActor
private final class FakeSFTPProfileSecrets: SFTPProfileSecretStore {
    private var values: [String: String] = [:]
    func read(_ kind: String, profileID: UUID) throws -> String? { values["\(profileID).\(kind)"] }
    func write(_ value: String, kind: String, profileID: UUID) throws { values["\(profileID).\(kind)"] = value }
    func delete(_ kind: String, profileID: UUID) throws { values.removeValue(forKey: "\(profileID).\(kind)") }
}

/// A real macOS OpenSSH daemon, bound only to loopback. All keys, authorized_keys,
/// configuration, logs and payloads are disposable. Never touches ~/.ssh or Keychain.
final class SFTPTestServer: @unchecked Sendable {
    let directory: URL
    let remote: URL
    let local: URL
    let userKey: URL
    let hostKeyURL: URL
    let username = NSUserName()
    let passphrase: String?
    private(set) var hostKey: SFTPHostKey
    private(set) var port: Int
    private var process: Process?
    private let exitGroup = DispatchGroup()
    private var stderrPipe: Pipe?
    private let logQueue = DispatchQueue(label: "sftp-test-sshd-log")
    private let executable: URL
    private var paused: [Int32] = []
    /// SFTP requests the server refuses (`internal-sftp -P`), such as `fsetstat`.
    private let deniedRequests: [String]
    private let subsystem: String?
    /// More `sshd_config` lines, such as a short `ClientAliveInterval`.
    private let extraConfig: [String]
    var diagnostics: String { (try? String(contentsOf: directory.appendingPathComponent("sshd.log"), encoding: .utf8)) ?? "" }

    /// `keyFormat` is ssh-keygen's `-m` (`PEM`, `PKCS8`) for the user key, `keyBits` its `-b`.
    init(passphrase: String?, keyType: String, cipher: String?, deniedRequests: [String] = [], extraConfig: [String] = [],
         keyFormat: String? = nil, keyBits: Int? = nil, subsystem: String? = nil) throws {
        self.subsystem = subsystem
        self.deniedRequests = deniedRequests
        self.extraConfig = extraConfig
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        executable = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RC_SFTP_TEST_SSHD"] ?? root.appendingPathComponent(".build/sftp-test-sshd/sshd").path)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw NSError(domain: "SFTPFixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Run scripts/test.sh to build the disposable SFTP test daemon"])
        }
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-sshd-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        remote = directory.appendingPathComponent("remote"); local = directory.appendingPathComponent("local")
        userKey = directory.appendingPathComponent("user"); hostKeyURL = directory.appendingPathComponent("host")
        self.passphrase = passphrase
        port = try LoopbackDaemon.freePort()
        do {
            try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            try Data("seed".utf8).write(to: remote.appendingPathComponent("seed.txt"))
            try Self.generateKey(at: userKey, type: keyType, passphrase: passphrase, cipher: cipher, format: keyFormat, bits: keyBits)
            try Self.generateKey(at: hostKeyURL)
            try Self.generateKey(at: directory.appendingPathComponent("host-ecdsa"), type: "ecdsa")
            hostKey = try SFTPHostKey(openSSHPublicKey: String(contentsOf: hostKeyURL.appendingPathExtension("pub"), encoding: .utf8))
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
        do { try start() } catch { stop(); throw error }
    }

    func replaceHostKey() throws {
        stopProcess()
        try FileManager.default.removeItem(at: hostKeyURL)
        try FileManager.default.removeItem(at: hostKeyURL.appendingPathExtension("pub"))
        try Self.generateKey(at: hostKeyURL)
        hostKey = try SFTPHostKey(openSSHPublicKey: String(contentsOf: hostKeyURL.appendingPathExtension("pub"), encoding: .utf8))
        try start()
    }

    static func generateKey(at url: URL, type: String = "ed25519", passphrase: String? = nil, cipher: String? = nil,
                            format: String? = nil, bits: Int? = nil) throws {
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        task.arguments = ["-q", "-t", type, "-N", passphrase ?? "", "-f", url.path] + (cipher.map { ["-Z", $0] } ?? [])
            + (format.map { ["-m", $0] } ?? []) + (bits.map { ["-b", String($0)] } ?? [])
        task.standardInput = FileHandle.nullDevice; task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw NSError(domain: "ssh-keygen", code: Int(task.terminationStatus)) }
    }

    private func start() throws {
        let config = directory.appendingPathComponent("sshd_config")
        let denied = deniedRequests.isEmpty ? "" : " -P " + deniedRequests.joined(separator: ",")
        let command = subsystem ?? "internal-sftp -u 0022\(denied)"
        let text = """
        ListenAddress 127.0.0.1
        Port \(port)
        HostKey \(hostKeyURL.path)
        HostKey \(directory.path)/host-ecdsa
        AuthorizedKeysFile \(userKey.path).pub
        PidFile \(directory.path)/sshd.pid
        StrictModes no
        UsePAM no
        PasswordAuthentication yes
        KbdInteractiveAuthentication no
        PubkeyAuthentication yes
        AllowUsers \(username)
        DisableForwarding yes
        PermitTTY no
        ForceCommand \(command)
        Subsystem sftp \(command)
        SshdSessionPath \(executable.deletingLastPathComponent().path)/sshd-session
        SshdAuthPath \(executable.deletingLastPathComponent().path)/sshd-auth
        LogLevel INFO
        """ + extraConfig.map { "\n" + $0 }.joined()
        try text.write(to: config, atomically: true, encoding: .utf8)
        let log = directory.appendingPathComponent("sshd.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let output = try FileHandle(forWritingTo: log); try output.seekToEnd()
        let pipe = Pipe()
        stderrPipe = pipe
        let ready = DispatchSemaphore(value: 0)
        var signaled = false
        var buffered = Data()
        pipe.fileHandleForReading.readabilityHandler = { [logQueue] handle in
            let chunk = handle.availableData
            logQueue.async {
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    try? output.close()
                    if !signaled {
                        signaled = true
                        ready.signal()
                    }
                    return
                }
                try? output.write(contentsOf: chunk)
                if !signaled {
                    buffered.append(chunk)
                    if let text = String(data: buffered, encoding: .utf8),
                       text.contains("Server listening on") {
                        signaled = true
                        ready.signal()
                    }
                }
            }
        }
        let child = Process(); child.executableURL = executable
        child.environment = ProcessInfo.processInfo.environment.merging(["RC_SFTP_TEST_SERVER": "1"], uniquingKeysWith: { _, new in new })
        child.arguments = ["-D", "-e", "-f", config.path]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice; child.standardError = pipe
        exitGroup.enter()
        child.terminationHandler = { [exitGroup] _ in exitGroup.leave() }
        do {
            try child.run(); process = child
        } catch {
            child.terminationHandler = nil
            exitGroup.leave()
            pipe.fileHandleForReading.readabilityHandler = nil
            logQueue.sync { try? output.close() }
            stderrPipe = nil
            throw error
        }
        _ = ready.wait(timeout: .now() + 3)
        if child.isRunning && LoopbackDaemon.acceptsConnections(port) { return }
        throw NSError(domain: "SFTPFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Local sshd not ready: " + diagnostics])
    }

    func pauseChildren() { paused = LoopbackDaemon.descendants(of: process); for pid in paused { _ = kill(pid, SIGSTOP) } }
    func resumeChildren() { for pid in paused { _ = kill(pid, SIGCONT) }; paused = [] }
    func interrupt() { stopProcess() }
    func restart() throws { stopProcess(); try start() }
    private func stopProcess() {
        resumeChildren()
        let children = LoopbackDaemon.descendants(of: process)
        for pid in children { _ = kill(pid, SIGTERM) }
        if let process, process.isRunning { process.terminate() }
        if exitGroup.wait(timeout: .now() + 2) == .timedOut, let process, process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            _ = exitGroup.wait(timeout: .now() + 1)
        }
        for pid in children where kill(pid, 0) == 0 { _ = kill(pid, SIGKILL) }
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        logQueue.sync {}
        stderrPipe = nil
        // Process.waitUntilExit can hang after a SIGSTOP/SIGCONT child tree on macOS.
        // The bounded exitGroup wait and exact PID termination above own cleanup.
        process = nil
    }
    func stop() { stopProcess(); try? FileManager.default.removeItem(at: directory) }
    deinit { stop() }
}

/// Accepts TCP but never sends an SSH banner; no external host or credentials.
private final class StalledSSHListener: @unchecked Sendable {
    let port: Int
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "sftp-stalled-fixture")
    private let lock = NSLock()
    private var acceptCount = 0
    private var acceptedDescriptors: [Int32] = []
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var readSource: DispatchSourceRead?

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        descriptor = fd
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0, listen(fd, 8) == 0 else { Darwin.close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        port = Int(UInt16(bigEndian: address.sin_port))
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainAcceptedConnections()
        }
        readSource = source
        source.resume()
    }

    private func drainAcceptedConnections() {
        var newlyAccepted: [Int32] = []
        while true {
            let client = Darwin.accept(descriptor, nil, nil)
            if client < 0 { break }
            newlyAccepted.append(client)
        }
        guard !newlyAccepted.isEmpty else { return }
        lock.lock()
        acceptedDescriptors.append(contentsOf: newlyAccepted)
        acceptCount += newlyAccepted.count
        let current = acceptCount
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var ready: [CheckedContinuation<Void, Never>] = []
        for entry in waiters {
            if current >= entry.target { ready.append(entry.continuation) }
            else { remaining.append(entry) }
        }
        waiters = remaining
        lock.unlock()
        for continuation in ready { continuation.resume() }
    }

    func waitUntilAcceptCount(_ target: Int, timeout: TimeInterval) async throws {
        let alreadyReached: Bool = lock.withLock { acceptCount >= target }
        if alreadyReached { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitAcceptCount(target)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw SFTPConnectionError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func awaitAcceptCount(_ target: Int) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if acceptCount >= target {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append((target: target, continuation: continuation))
            lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        let source = readSource
        readSource = nil
        let pending = waiters
        waiters.removeAll()
        let clients = acceptedDescriptors
        acceptedDescriptors.removeAll()
        lock.unlock()
        source?.cancel()
        for entry in pending { entry.continuation.resume() }
        for client in clients { Darwin.close(client) }
        Darwin.close(descriptor)
    }
}
final class SFTPStreamingSafetyTests: XCTestCase {
    func testDownloadStreamsLargeGeneratedFileInBoundedChunks() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("large.bin")
        let total = UInt64(16 * 1024 * 1024 + 17)
        let stream = GeneratedSFTPReadStream(total: total)
        let count = try await SFTPDownloadWriter.write(to: destination, quarantine: .test, expectedSize: total) { offset, length in
            await stream.read(offset: offset, length: length, isMainThread: Thread.isMainThread)
        }
        XCTAssertEqual(count, total)
        let metrics = await stream.metrics()
        XCTAssertEqual(metrics.maximumRequest, SFTPDownloadWriter.chunkBytes)
        XCTAssertEqual(metrics.maximumResponse, Int(SFTPDownloadWriter.chunkBytes))
        XCTAssertGreaterThan(metrics.reads, 256)
        XCTAssertFalse(metrics.ranOnMainThread)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.uint64Value, total)
        let handle = try FileHandle(forReadingFrom: destination)
        defer { try? handle.close() }
        XCTAssertEqual(try handle.read(upToCount: 16), Data(repeating: 0x5A, count: 16))
        try handle.seek(toOffset: total - 17)
        XCTAssertEqual(try handle.read(upToCount: 17), Data(repeating: 0x5A, count: 17))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["large.bin"])
    }

    func testCancelledDownloadRemovesPartialFileAndDoesNotPublishTarget() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("cancelled.bin")
        let gate = SafetyAsyncGate()
        let task = Task {
            try await SFTPDownloadWriter.write(to: destination, quarantine: .test) { offset, length in
                if offset > 0 { await gate.suspend() }
                return Data(repeating: 0x41, count: Int(length))
            }
        }
        await gate.waitUntilStarted()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("Cancelled downloads must fail") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testDownloadDoesNotOverwriteExistingTargetAndCleansStaging() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("existing.bin")
        let original = Data("keep me".utf8)
        try original.write(to: destination)
        let stream = GeneratedSFTPReadStream(total: 10)
        do {
            _ = try await SFTPDownloadWriter.write(to: destination, quarantine: .test, expectedSize: 10) { offset, length in
                await stream.read(offset: offset, length: length, isMainThread: Thread.isMainThread)
            }
            XCTFail("The existing target must not be replaced")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists) }
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["existing.bin"])
    }

    func testDownloadRejectsSizeChangeAndOversizedResponseWithoutPartialOutput() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("changed.bin")
        let stream = GeneratedSFTPReadStream(total: 10)
        do {
            _ = try await SFTPDownloadWriter.write(to: destination, quarantine: .test, expectedSize: 20) { offset, length in
                await stream.read(offset: offset, length: length, isMainThread: Thread.isMainThread)
            }
            XCTFail("Short files must not be published")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .downloadSizeChanged) }
        do {
            _ = try await SFTPDownloadWriter.write(to: destination, quarantine: .test) { _, length in
                Data(repeating: 0, count: Int(length) + 1)
            }
            XCTFail("Oversized responses must be rejected")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .invalidDownloadChunk) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testDownloadNeitherPublishesNorRemovesAFileThatReplacedItsHiddenFile() async throws {
        for fails in [true, false] {
            let directory = try temporaryDirectory()
            let destination = directory.appendingPathComponent("file.bin")
            var failure: LocalCopyExecutionFailure?
            do {
                _ = try await SFTPDownloadWriter.write(to: destination, quarantine: .test, finishReading: {
                    let hidden = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
                    replaceFile(at: directory.appendingPathComponent(hidden), with: "foreign", temporary: directory)
                    if fails { throw SFTPConnectionError.notConnected }
                }) { offset, _ in offset == 0 ? Data("payload".utf8) : Data() }
                XCTFail("The hidden file was replaced (fails: \(fails))")
            } catch {
                failure = error as? LocalCopyExecutionFailure
                XCTAssertNotNil(failure, "fails: \(fails): \(error)")
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(names.map { try? String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }, ["foreign"])
            XCTAssertFalse(names.contains("file.bin"), "fails: \(fails)")
            XCTAssertEqual(failure?.affectedPaths.map(\.lastPathComponent), names)
            XCTAssertEqual(failure?.disposition, .partialUncertain)
        }
    }

    func testRemoteCloseFailureDoesNotPublishDownloadedFile() async throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("close-failed.bin")
        let stream = GeneratedSFTPReadStream(total: 10)
        do {
            _ = try await SFTPDownloadWriter.write(
                to: destination, quarantine: .test, expectedSize: 10,
                finishReading: { throw SFTPConnectionError.notConnected }
            ) { offset, length in
                await stream.read(offset: offset, length: length, isMainThread: Thread.isMainThread)
            }
            XCTFail("Remote close failure must prevent publication")
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .notConnected) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @MainActor
    func testCancelledLateSFTPConnectionDisconnectsWithoutPublishing() async throws {
        let defaults = try isolatedTestDefaults().defaults
        let secrets = FakeSFTPProfileSecrets()
        let gate = SafetyAsyncGate()
        let disconnected = expectation(description: "Late session is disconnected")
        let manager = SFTPConnectionManagerModel(
            profilesStore: SFTPProfileStore(defaults: defaults), secrets: secrets,
            connectService: { _, _, _, _ in await gate.suspend() },
            disconnectService: { _ in disconnected.fulfill() }
        )
        manager.draft.id = UUID()
        manager.draft.name = "offline fixture"
        manager.draft.host = "example.invalid"
        manager.draft.username = "user"
        manager.draft.password = "password"
        let key = try syntheticHostKey()
        try secrets.write(String(openSSHPublicKey: key), kind: "hostkey", profileID: try XCTUnwrap(manager.draft.id))
        var published = false
        manager.onConnected = { _, _ in published = true }
        manager.connect()
        await gate.waitUntilStarted()
        XCTAssertTrue(manager.isConnecting)
        manager.cancel()
        XCTAssertFalse(manager.isConnecting)
        await gate.release()
        await fulfillment(of: [disconnected], timeout: 2)
        XCTAssertFalse(published)
        XCTAssertNil(manager.connectedProfile)
        XCTAssertFalse(manager.isConnecting)
        XCTAssertFalse(manager.showTrustConfirmation)
        XCTAssertNil(manager.statusMessage)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SFTPStreaming-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}

private actor GeneratedSFTPReadStream {
    let total: UInt64
    private var maximumRequest: UInt32 = 0
    private var maximumResponse = 0
    private var reads = 0
    private var ranOnMainThread = false

    init(total: UInt64) { self.total = total }

    func read(offset: UInt64, length: UInt32, isMainThread: Bool) -> Data {
        maximumRequest = max(maximumRequest, length)
        reads += 1
        ranOnMainThread = ranOnMainThread || isMainThread
        let count = Int(min(UInt64(length), total - min(total, offset)))
        maximumResponse = max(maximumResponse, count)
        return Data(repeating: 0x5A, count: count)
    }

    func metrics() -> (maximumRequest: UInt32, maximumResponse: Int, reads: Int, ranOnMainThread: Bool) {
        (maximumRequest, maximumResponse, reads, ranOnMainThread)
    }
}

/// An intentionally cancellation-insensitive operation reproduces late transport completion.
private actor SafetyAsyncGate {
    private var started = false
    private var released = false
    private var operation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { operation = $0 }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        operation?.resume()
        operation = nil
    }
}

private final class SFTPOperationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.lock(); isSet = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return isSet }
}
