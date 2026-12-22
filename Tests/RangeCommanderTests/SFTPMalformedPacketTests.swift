import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// A server that breaks the SSH protocol must cause an error, never end the app (#283).
/// Without the patches in `ThirdParty/LibSSH2/patches` libssh2 aborts or crashes this process.
final class SFTPMalformedPacketTests: XCTestCase {
    func testDisposableServerCompletesAHandshake() async throws {
        let server = try MalformedSSHServer(.serviceAccept)
        defer { server.stop() }
        let key = try await SFTPConnectionService.observeHostKey(host: "127.0.0.1", port: server.port)
        XCTAssertEqual(key.wireData, server.hostKeyBlob)
        XCTAssertNil(server.failure)
    }

    func testTooShortGCMPacketIsAnError() async throws {
        try await assertHandshakeFails(.shortGCMPacket(firstBlockOnly: false))
    }

    func testFirstBlockOfATooShortGCMPacketIsAnError() async throws {
        try await assertHandshakeFails(.shortGCMPacket(firstBlockOnly: true))
    }

    func testServerCannotSelectAKeyExchangePseudoMethod() async throws {
        try await assertHandshakeFails(.pseudoKeyExchange)
    }

    private func assertHandshakeFails(_ reply: MalformedSSHServer.Reply, line: UInt = #line) async throws {
        let server = try MalformedSSHServer(reply)
        defer { server.stop() }
        let start = Date()
        do {
            _ = try await SFTPConnectionService.observeHostKey(host: "127.0.0.1", port: server.port)
            XCTFail("The handshake must fail", line: line)
        } catch { XCTAssertEqual(error as? SFTPConnectionError, .transportFailed, line: line) }
        // The server keeps the connection open, so the packet itself must be refused.
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, line: line)
        XCTAssertTrue(server.replied, "The server must get as far as its reply", line: line)
        XCTAssertNil(server.failure, line: line)
    }
}

/// Serves one connection on 127.0.0.1: curve25519-sha256, ssh-ed25519 and AES-256-GCM.
/// It sends one encrypted packet and then waits for the client to close.
private final class MalformedSSHServer: @unchecked Sendable {
    enum Reply { case serviceAccept, shortGCMPacket(firstBlockOnly: Bool), pseudoKeyExchange }

    let port: Int
    let hostKeyBlob: Data
    private let hostKey = Curve25519.Signing.PrivateKey()
    private let reply: Reply
    private let listener: Int32
    private let done = DispatchGroup()
    private let lock = NSLock()
    private var storedFailure: Error?
    private var storedReplied = false
    private var input = Data()

    var failure: Error? { lock.withLock { storedFailure } }
    var replied: Bool { lock.withLock { storedReplied } }

    init(_ reply: Reply) throws {
        self.reply = reply
        hostKeyBlob = Self.string("ssh-ed25519") + Self.string(hostKey.publicKey.rawRepresentation)
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard ready else { Darwin.close(descriptor); throw POSIXError(.EADDRNOTAVAIL) }
        listener = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
        DispatchQueue(label: "sftp-malformed-fixture").async(group: done) { [self] in
            do { try serve() } catch { lock.withLock { storedFailure = error } }
        }
    }

    /// Every wait in `serve` ends within its own timeout.
    func stop() {
        done.wait()
        Darwin.close(listener)
    }

    private func serve() throws {
        try waitForInput(listener)
        let client = accept(listener, nil, nil)
        guard client >= 0 else { throw POSIXError(.ECONNABORTED) }
        defer { Darwin.close(client) }
        var enabled: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))

        let serverVersion = "SSH-2.0-RangeCommanderFixture"
        try send(Data((serverVersion + "\r\n").utf8), to: client)
        let clientVersion = try readLine(from: client)
        let clientInit = try readPacket(from: client)

        var keyExchange = "curve25519-sha256"
        if case .pseudoKeyExchange = reply { keyExchange = "ext-info-c" }
        let cipher = "aes256-gcm@openssh.com", mac = "hmac-sha2-256"
        var serverInit = Data([20]) + Data(repeating: 7, count: 16)
        for names in [keyExchange, "ssh-ed25519", cipher, cipher, mac, mac, "none", "none", "", ""] { serverInit += Self.string(names) }
        serverInit += Data(count: 5) // no guessed packet, reserved
        try send(Self.packet(serverInit), to: client)
        if case .pseudoKeyExchange = reply { return try finish(client) }

        let ecdhInit = try readPacket(from: client)
        guard ecdhInit.count == 37, ecdhInit.first == 30 else { throw POSIXError(.EPROTO) }
        let clientPublic = Data(ecdhInit.suffix(32))
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let serverPublic = ephemeral.publicKey.rawRepresentation
        let agreed = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: clientPublic))
        let secret = Self.mpint(agreed.withUnsafeBytes { Data($0) })

        var transcript = Data()
        for part in [Data(clientVersion.utf8), Data(serverVersion.utf8), clientInit, serverInit, hostKeyBlob, clientPublic, serverPublic] {
            transcript += Self.string(part)
        }
        let hash = Data(SHA256.hash(data: transcript + secret))
        let signature = Self.string("ssh-ed25519") + Self.string(try hostKey.signature(for: hash))
        let ecdhReply = Data([31]) + Self.string(hostKeyBlob) + Self.string(serverPublic) + Self.string(signature)

        // RFC 4253, section 7.2: "B" is the server-to-client IV, "D" the key.
        func derive(_ letter: String) -> Data { Data(SHA256.hash(data: secret + hash + Data(letter.utf8) + hash)) }
        let key = SymmetricKey(data: derive("D")), nonce = try AES.GCM.Nonce(data: derive("B").prefix(12))
        let encrypted: Data
        if case .shortGCMPacket(let firstBlockOnly) = reply {
            // The zeros give a valid padding length, so only the packet length is wrong.
            let length = Self.uint32(4)
            let sealed = try AES.GCM.seal(Data(count: 20), using: key, nonce: nonce, authenticating: length)
            encrypted = (length + sealed.ciphertext).prefix(firstBlockOnly ? 16 : 24)
        } else {
            let accept = Data([6]) + Self.string("ssh-userauth")
            let plain = Data([UInt8(31 - accept.count)]) + accept + Data(count: 31 - accept.count)
            let length = Self.uint32(plain.count)
            let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce, authenticating: length)
            encrypted = length + sealed.ciphertext + sealed.tag
        }
        try send(Self.packet(ecdhReply) + Self.packet(Data([21])) + encrypted, to: client)
        try finish(client)
    }

    private func finish(_ client: Int32) throws {
        lock.withLock { storedReplied = true }
        repeat { input.removeAll() } while try receive(from: client)
    }

    // MARK: Encoding

    private static func uint32(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
    private static func string(_ value: Data) -> Data { uint32(value.count) + value }
    private static func string(_ value: String) -> Data { string(Data(value.utf8)) }
    private static func mpint(_ value: Data) -> Data {
        let digits = Data(value.drop { $0 == 0 })
        return string((digits.first ?? 0) >= 0x80 ? Data([0]) + digits : digits)
    }
    /// An unencrypted packet: a multiple of 8 bytes with at least 4 bytes of padding.
    private static func packet(_ payload: Data) -> Data {
        let padding = 4 + (16 - (payload.count + 9) % 8) % 8
        return uint32(payload.count + padding + 1) + Data([UInt8(padding)]) + payload + Data(count: padding)
    }

    // MARK: Socket

    private func waitForInput(_ descriptor: Int32) throws {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 10_000) == 1 else { throw POSIXError(.ETIMEDOUT) }
    }

    /// Returns false when the client has closed the connection.
    private func receive(from client: Int32) throws -> Bool {
        try waitForInput(client)
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = recv(client, &bytes, bytes.count, 0)
        if count > 0 { input += bytes.prefix(count) }
        return count > 0
    }

    private func take(_ count: Int, from client: Int32) throws -> Data {
        while input.count < count { guard try receive(from: client) else { throw POSIXError(.ECONNRESET) } }
        defer { input = Data(input.dropFirst(count)) }
        return Data(input.prefix(count))
    }

    private func readLine(from client: Int32) throws -> String {
        var line = Data()
        while line.last != UInt8(ascii: "\n") { line += try take(1, from: client) }
        return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private func readPacket(from client: Int32) throws -> Data {
        let length = try take(4, from: client).reduce(0) { $0 << 8 | Int($1) }
        let body = try take(length, from: client)
        guard let padding = body.first, Int(padding) < length else { throw POSIXError(.EPROTO) }
        return Data(body.dropFirst().dropLast(Int(padding)))
    }

    private func send(_ data: Data, to client: Int32) throws {
        let sent = data.withUnsafeBytes { Darwin.send(client, $0.baseAddress, $0.count, 0) }
        guard sent == data.count else { throw POSIXError(.EPIPE) }
    }
}
