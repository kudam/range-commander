import Foundation
import XCTest
@testable import RangeCommander

/// #220: ECDSA and PEM private keys, and distinct messages for an unsupported key type,
/// a wrong passphrase and a damaged file. Keys are disposable, made by `/usr/bin/ssh-keygen`
/// (or synthesized from random bytes) in an owned temporary folder; only the loopback test
/// sshd is used. No assertion message contains key material or a passphrase.
final class SFTPKeyFormatTests: XCTestCase {
    private struct KeyCase {
        let name: String
        let type: String
        let bits: Int?
        let format: String?
        let passphrase: String?
        /// Lines the generated file must contain, so the case really tests that format.
        let markers: [String]
        /// ssh-keygen's `-Z`: an OpenSSH key cipher other than the default aes256-ctr.
        var cipher: String? = nil
    }

    private static let passphrase = "key-format-fixture-passphrase"

    private static let keyCases: [KeyCase] = [
        KeyCase(name: "OpenSSH ECDSA nistp256", type: "ecdsa", bits: 256, format: nil, passphrase: nil,
                markers: ["-----BEGIN OPENSSH PRIVATE KEY-----"]),
        KeyCase(name: "OpenSSH ECDSA nistp384", type: "ecdsa", bits: 384, format: nil, passphrase: nil,
                markers: ["-----BEGIN OPENSSH PRIVATE KEY-----"]),
        KeyCase(name: "OpenSSH ECDSA nistp521", type: "ecdsa", bits: 521, format: nil, passphrase: nil,
                markers: ["-----BEGIN OPENSSH PRIVATE KEY-----"]),
        KeyCase(name: "OpenSSH ECDSA nistp256 with passphrase", type: "ecdsa", bits: 256, format: nil, passphrase: passphrase,
                markers: ["-----BEGIN OPENSSH PRIVATE KEY-----"]),
        // AES-GCM appends a 16-byte tag after the encrypted key: the bridge's frame check allows it.
        KeyCase(name: "OpenSSH Ed25519 aes256-gcm with passphrase", type: "ed25519", bits: nil, format: nil, passphrase: passphrase,
                markers: ["-----BEGIN OPENSSH PRIVATE KEY-----"], cipher: "aes256-gcm@openssh.com"),
        KeyCase(name: "PEM RSA", type: "rsa", bits: 2048, format: "PEM", passphrase: nil,
                markers: ["-----BEGIN RSA PRIVATE KEY-----"]),
        KeyCase(name: "PEM RSA with passphrase", type: "rsa", bits: 2048, format: "PEM", passphrase: passphrase,
                markers: ["-----BEGIN RSA PRIVATE KEY-----", "Proc-Type: 4,ENCRYPTED"]),
        KeyCase(name: "PEM EC", type: "ecdsa", bits: 256, format: "PEM", passphrase: nil,
                markers: ["-----BEGIN EC PRIVATE KEY-----"]),
        KeyCase(name: "PEM EC with passphrase", type: "ecdsa", bits: 384, format: "PEM", passphrase: passphrase,
                markers: ["-----BEGIN EC PRIVATE KEY-----", "Proc-Type: 4,ENCRYPTED"]),
        KeyCase(name: "PKCS#8 RSA", type: "rsa", bits: 2048, format: "PKCS8", passphrase: nil,
                markers: ["-----BEGIN PRIVATE KEY-----"]),
        KeyCase(name: "PKCS#8 RSA with passphrase", type: "rsa", bits: 2048, format: "PKCS8", passphrase: passphrase,
                markers: ["-----BEGIN ENCRYPTED PRIVATE KEY-----"]),
        KeyCase(name: "PKCS#8 EC", type: "ecdsa", bits: 521, format: "PKCS8", passphrase: nil,
                markers: ["-----BEGIN PRIVATE KEY-----"]),
        KeyCase(name: "PKCS#8 EC with passphrase", type: "ecdsa", bits: 256, format: "PKCS8", passphrase: passphrase,
                markers: ["-----BEGIN ENCRYPTED PRIVATE KEY-----"]),
    ]

    /// Every case: the import accepts the key (parser and profile save) and the key signs in
    /// to the loopback server, which has only that key's public half in its authorized keys.
    @MainActor
    func testECDSAAndPEMKeysAreAcceptedOnImportAndSignIn() async throws {
        for keyCase in Self.keyCases {
            let server = try SFTPTestServer(passphrase: keyCase.passphrase, keyType: keyCase.type, cipher: keyCase.cipher,
                                            keyFormat: keyCase.format, keyBits: keyCase.bits)
            addTeardownBlock { server.stop() }
            defer { server.stop() }
            let data = try Data(contentsOf: server.userKey)
            let text = String(decoding: data, as: UTF8.self)
            for marker in keyCase.markers {
                XCTAssertTrue(text.contains(marker), "\(keyCase.name): ssh-keygen did not write the expected format")
            }

            do {
                _ = try SFTPPrivateKeyParser.authenticationMethod(username: server.username, data: data, passphrase: keyCase.passphrase)
            } catch {
                XCTFail("\(keyCase.name): import validation rejected the key: \(Self.describe(error))")
            }

            let manager = managerFixture()
            manager.draft.name = "Key format"; manager.draft.host = "127.0.0.1"; manager.draft.port = String(server.port)
            manager.draft.username = server.username; manager.draft.path = server.remote.path
            manager.importPrivateKey(from: server.userKey)
            manager.draft.privateKeyPassphrase = keyCase.passphrase ?? ""
            XCTAssertTrue(manager.saveProfile(), "\(keyCase.name): saving the profile rejected the key: \(manager.statusMessage ?? "-")")
            manager.clearTransientSecrets()

            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          credential: .privateKey(data, passphrase: keyCase.passphrase),
                                          trustedHostKey: server.hostKey, rootPath: server.remote.path)
                let entries = try await service.list(directory: server.remote.path)
                XCTAssertTrue(entries.contains { $0.name == "seed.txt" }, "\(keyCase.name): listing after sign-in")
            } catch {
                XCTFail("\(keyCase.name): sign-in failed: \(Self.describe(error))")
            }
            await service.disconnect()
        }
    }

    /// An unsupported key type, a wrong passphrase, a missing passphrase and a damaged file are
    /// four different errors, at import, when saving a profile and when signing in.
    @MainActor
    func testUnsupportedKeyWrongPassphraseAndDamagedFileGetDistinctErrors() async throws {
        let directory = try temporaryDirectory()
        let passphrase = Self.passphrase

        let encryptedOpenSSH = directory.appendingPathComponent("encrypted-ed25519")
        try SFTPTestServer.generateKey(at: encryptedOpenSSH, type: "ed25519", passphrase: passphrase)
        let encryptedPEM = directory.appendingPathComponent("encrypted-pem-rsa")
        try SFTPTestServer.generateKey(at: encryptedPEM, type: "rsa", passphrase: passphrase, format: "PEM", bits: 2048)
        let encryptedPKCS8 = directory.appendingPathComponent("encrypted-pkcs8-ecdsa")
        try SFTPTestServer.generateKey(at: encryptedPKCS8, type: "ecdsa", passphrase: passphrase, format: "PKCS8")
        let chacha = directory.appendingPathComponent("chacha-ed25519")
        try SFTPTestServer.generateKey(at: chacha, type: "ed25519", passphrase: passphrase, cipher: "chacha20-poly1305@openssh.com")
        let plainOpenSSH = directory.appendingPathComponent("plain-ed25519")
        try SFTPTestServer.generateKey(at: plainOpenSSH, type: "ed25519")
        let plainPEM = directory.appendingPathComponent("plain-pem-rsa")
        try SFTPTestServer.generateKey(at: plainPEM, type: "rsa", format: "PEM", bits: 2048)

        typealias Sample = (name: String, data: Data, passphrase: String?)
        let groups: [(expected: SFTPConnectionError, samples: [Sample])] = [
            (.privateKeyUnsupported, [
                // ssh-keygen cannot make either without a security key (sk) or at all (DSA,
                // removed from OpenSSH 10): both are well-formed containers of random bytes.
                ("OpenSSH sk-ssh-ed25519 container", Self.syntheticSecurityKey(), nil),
                ("OpenSSH ssh-dss container", Self.syntheticDSAKey(), nil),
                // The pinned libssh2 cannot decrypt this OpenSSH key cipher.
                ("OpenSSH Ed25519, chacha20-poly1305 cipher", try Data(contentsOf: chacha), passphrase),
            ]),
            (.privateKeyPassphraseWrong, [
                ("OpenSSH Ed25519, wrong passphrase", try Data(contentsOf: encryptedOpenSSH), "wrong-passphrase"),
                ("PEM RSA, wrong passphrase", try Data(contentsOf: encryptedPEM), "wrong-passphrase"),
                ("PKCS#8 EC, wrong passphrase", try Data(contentsOf: encryptedPKCS8), "wrong-passphrase"),
            ]),
            (.privateKeyPassphraseRequired, [
                ("OpenSSH Ed25519, no passphrase", try Data(contentsOf: encryptedOpenSSH), nil),
                ("PEM RSA, no passphrase", try Data(contentsOf: encryptedPEM), nil),
                ("PKCS#8 EC, empty passphrase", try Data(contentsOf: encryptedPKCS8), ""),
            ]),
            (.invalidPrivateKey, [
                ("OpenSSH Ed25519, a line removed", try Self.removingLine(2, from: plainOpenSSH), nil),
                ("PEM RSA, a line removed", try Self.removingLine(3, from: plainPEM), nil),
                ("Not a key", Data("invalid key\n".utf8), nil),
            ]),
        ]

        for (expected, samples) in groups {
            for sample in samples {
                let result = Result { try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: sample.data, passphrase: sample.passphrase) }
                guard case .failure(let error) = result else { XCTFail("\(sample.name): the key must be rejected"); continue }
                XCTAssertEqual(error as? SFTPConnectionError, expected, "\(sample.name): import")
                XCTAssertFalse(error.localizedDescription.contains(passphrase), "\(sample.name): the message must not contain the passphrase")
            }
        }
        let messages = groups.map(\.expected.localizedDescription)
        XCTAssertEqual(Set(messages).count, groups.count, "The four cases must have different messages: \(messages)")
        let supported = groups[0].expected.localizedDescription
        for name in ["RSA", "Ed25519", "ECDSA", "OpenSSH", "PEM", "PKCS#8"] {
            XCTAssertTrue(supported.contains(name), "The unsupported-key message must name \(name): \(supported)")
        }
        XCTAssertFalse(groups[2].expected.localizedDescription.contains("RSA"), "The missing-passphrase message names no key type")

        // Saving a profile shows the same messages.
        for (expected, samples) in groups {
            let sample = samples[0]
            let manager = managerFixture()
            manager.draft.name = "Key error"; manager.draft.host = "127.0.0.1"; manager.draft.port = "22"
            manager.draft.username = "fixture"; manager.draft.authenticationType = .privateKey
            manager.draft.privateKeyData = sample.data; manager.draft.privateKeyFileName = "temporary-test-key"
            manager.draft.privateKeyPassphrase = sample.passphrase ?? ""
            XCTAssertFalse(manager.saveProfile(), "\(sample.name): the profile must not be saved")
            XCTAssertEqual(manager.statusMessage, expected.localizedDescription, "\(sample.name): profile save message")
            manager.clearTransientSecrets()
        }

        // Signing in reports the same error as the import, after the host key check.
        let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil)
        addTeardownBlock { server.stop() }
        for (expected, samples) in groups {
            for sample in samples {
                let service = SFTPConnectionService(quarantine: .test)
                do {
                    try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                              credential: .privateKey(sample.data, passphrase: sample.passphrase),
                                              trustedHostKey: server.hostKey, rootPath: server.remote.path)
                    XCTFail("\(sample.name): sign-in must fail")
                } catch {
                    XCTAssertEqual(error as? SFTPConnectionError, expected, "\(sample.name): sign-in")
                }
                await service.disconnect()
            }
        }
        XCTAssertFalse(server.diagnostics.contains("Accepted publickey"), "No rejected key may sign in")
        server.stop()
    }

    /// An encrypted OpenSSH key whose bcrypt KDF options are malformed. libssh2 1.11.1 frees
    /// its derived-key buffer twice on these paths (`_libssh2_openssh_pem_parse_data`), which
    /// ends the process; the bridge must refuse the file before its decoder runs.
    @MainActor
    func testMalformedOpenSSHKDFOptionsAreDamagedAndNeverReachTheDecoder() async throws {
        let directory = try temporaryDirectory()
        let passphrase = Self.passphrase
        let source = directory.appendingPathComponent("encrypted-ed25519")
        try SFTPTestServer.generateKey(at: source, type: "ed25519", passphrase: passphrase)
        let original = try Self.openSSHBody(of: source)
        // magic (15) + string "aes256-ctr" (14) + string "bcrypt" (10) + kdfoptions length (4)
        let saltLength = 15 + 14 + 10 + 4
        XCTAssertEqual(Array(original[saltLength..<(saltLength + 4)]), [0, 0, 0, 16], "fixture: a 16-byte salt")
        func patched(_ offset: Int, _ value: UInt32) -> Data {
            var body = original
            withUnsafeBytes(of: value.bigEndian) { body.replaceSubrange(offset..<(offset + 4), with: $0) }
            return Self.openSSHKey(body)
        }
        let rounds = saltLength + 4 + 16
        let damaged: [(name: String, data: Data)] = [
            ("salt length past the KDF options", patched(saltLength, 0x08C0_0010)),
            ("empty salt", patched(saltLength, 0)),
            ("salt that leaves no room for the rounds", patched(saltLength, 20)),
            ("zero rounds", patched(rounds, 0)),
        ]
        let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil)
        addTeardownBlock { server.stop() }
        for sample in damaged {
            let result = Result { try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: sample.data, passphrase: passphrase) }
            guard case .failure(let error) = result else { XCTFail("\(sample.name): the key must be rejected"); continue }
            XCTAssertEqual(error as? SFTPConnectionError, .invalidPrivateKey, "\(sample.name): import")
            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          credential: .privateKey(sample.data, passphrase: passphrase),
                                          trustedHostKey: server.hostKey, rootPath: server.remote.path)
                XCTFail("\(sample.name): sign-in must fail")
            } catch {
                XCTAssertEqual(error as? SFTPConnectionError, .invalidPrivateKey, "\(sample.name): sign-in")
            }
            await service.disconnect()
        }
        // A KDF cost far beyond any real key is refused at once instead of running for hours.
        let started = ContinuousClock.now
        let costly = Result { try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: patched(rounds, .max), passphrase: passphrase) }
        guard case .failure(let error) = costly else { return XCTFail("An excessive KDF cost must be refused") }
        XCTAssertEqual(error as? SFTPConnectionError, .privateKeyUnsupported)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        // The unchanged key still decodes.
        XCTAssertNoThrow(try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: Self.openSSHKey(original), passphrase: passphrase))
    }

    /// OpenSSH base64 without its `=` padding: libssh2 1.11.1 `_libssh2_base64_decode` allocates
    /// for whole 4-character groups only and writes one or two bytes past its buffer. The bridge
    /// must refuse such a file as damaged before the decoder runs.
    func testOpenSSHKeyWithoutBase64PaddingIsDamaged() throws {
        let directory = try temporaryDirectory()
        var padded = 0
        for (type, bits) in [("ecdsa", 256), ("ecdsa", 384), ("ecdsa", 521), ("ed25519", 0), ("rsa", 2048)] {
            let key = directory.appendingPathComponent("\(type)-\(bits)")
            try SFTPTestServer.generateKey(at: key, type: type, bits: bits > 0 ? bits : nil)
            let text = try String(contentsOf: key, encoding: .utf8)
            XCTAssertNoThrow(try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: Data(text.utf8), passphrase: nil),
                             "\(type) \(bits): the padded key decodes")
            guard text.contains("=") else { continue }
            padded += 1
            let stripped = Data(text.replacingOccurrences(of: "=", with: "").utf8)
            let result = Result { try SFTPPrivateKeyParser.authenticationMethod(username: "fixture", data: stripped, passphrase: nil) }
            guard case .failure(let error) = result else { XCTFail("\(type) \(bits): unpadded base64 must be refused"); continue }
            XCTAssertEqual(error as? SFTPConnectionError, .invalidPrivateKey, "\(type) \(bits)")
        }
        XCTAssertGreaterThan(padded, 0, "fixture: at least one key needs base64 padding")
    }

    // MARK: - Fixtures

    private static func describe(_ error: Error) -> String {
        if let error = error as? SFTPConnectionError { return "\(error)" }
        return "\(type(of: error))"
    }

    @MainActor private func managerFixture() -> SFTPConnectionManagerModel {
        let defaults = try! isolatedTestDefaults().defaults
        let manager = SFTPConnectionManagerModel(profilesStore: SFTPProfileStore(defaults: defaults), secrets: InMemorySFTPSecrets())
        manager.serviceFactory = { SFTPConnectionService(quarantine: .test) }
        return manager
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommander-keyformat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private static func openSSHBody(of url: URL) throws -> Data {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("-----") }
        return try XCTUnwrap(Data(base64Encoded: lines.joined()))
    }

    private static func openSSHKey(_ body: Data) -> Data {
        let encoded = body.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(encoded)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
    }

    private static func removingLine(_ index: Int, from url: URL) throws -> Data {
        var lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
        lines.remove(at: index)
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func randomBytes(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    private static func sshString(_ data: Data) -> Data {
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
    }

    private static func sshString(_ text: String) -> Data { sshString(Data(text.utf8)) }

    /// An unencrypted OpenSSH private key container (PROTOCOL.key) around the given fields.
    private static func syntheticOpenSSHKey(type: String, publicFields: [Data], privateFields: Data) -> Data {
        let publicBlob = sshString(type) + publicFields.map { sshString($0) }.reduce(Data(), +)
        let check = withUnsafeBytes(of: UInt32.random(in: 0...UInt32.max).bigEndian) { Data($0) }
        var privateSection = check + check + sshString(type) + privateFields + sshString("")
        var pad: UInt8 = 1
        while privateSection.count % 8 != 0 { privateSection.append(pad); pad += 1 }
        let body = Data("openssh-key-v1".utf8) + Data([0]) + sshString("none") + sshString("none") + sshString(Data())
            + withUnsafeBytes(of: UInt32(1).bigEndian) { Data($0) } + sshString(publicBlob) + sshString(privateSection)
        let encoded = body.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(encoded)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
    }

    private static func syntheticSecurityKey() -> Data {
        let publicKey = randomBytes(32)
        let privateFields = sshString(publicKey) + sshString("ssh:") + Data([0x01]) + sshString(randomBytes(32)) + sshString(Data())
        return syntheticOpenSSHKey(type: "sk-ssh-ed25519@openssh.com", publicFields: [publicKey, Data("ssh:".utf8)],
                                   privateFields: privateFields)
    }

    private static func syntheticDSAKey() -> Data {
        let p = Data([0x00, 0x81]) + randomBytes(127), q = Data([0x00]) + randomBytes(20)
        let g = randomBytes(128), y = randomBytes(128), x = randomBytes(20)
        return syntheticOpenSSHKey(type: "ssh-dss", publicFields: [p, q, g, y],
                                   privateFields: [p, q, g, y, x].map { sshString($0) }.reduce(Data(), +))
    }
}

/// Profile secrets in memory only: tests never use the Keychain.
@MainActor
final class InMemorySFTPSecrets: SFTPProfileSecretStore {
    private var values: [String: String] = [:]
    func read(_ kind: String, profileID: UUID) throws -> String? { values["\(profileID).\(kind)"] }
    func write(_ value: String, kind: String, profileID: UUID) throws { values["\(profileID).\(kind)"] = value }
    func delete(_ kind: String, profileID: UUID) throws { values.removeValue(forKey: "\(profileID).\(kind)") }
}
