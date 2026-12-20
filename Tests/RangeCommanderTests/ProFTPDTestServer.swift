import Darwin
import XCTest
@testable import RangeCommander

/// Shared by the unprivileged OpenSSH and ProFTPD fixtures.
enum LoopbackDaemon {
    static func descendants(of process: Process?) -> [Int32] {
        guard let process else { return [] }
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/ps"); child.arguments = ["-axo", "pid=,ppid="]
        let output = Pipe(); child.standardOutput = output
        guard (try? child.run()) != nil else { return [] }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        child.waitUntilExit()
        let pairs = text.split(separator: "\n").compactMap { line -> (Int32, Int32)? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { return nil }
            return (pid, parent)
        }
        var known: Set<Int32> = [process.processIdentifier]
        while true {
            let added = pairs.filter { known.contains($0.1) }.map(\.0)
            let previous = known.count; known.formUnion(added)
            if previous == known.count { break }
        }
        known.remove(process.processIdentifier)
        return Array(known)
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }
    static func acceptsConnections(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { return false }; defer { Darwin.close(fd) }
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_port = UInt16(port).bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
    }
}

final class ProFTPDTestServer {
    static let kinds = ["proftpd", "proftpd-ftps"]
    let directory: URL
    var remote: URL { directory.appendingPathComponent("remote") }
    var local: URL { directory.appendingPathComponent("local") }
    private let password = UUID().uuidString
    private let process = Process()
    private let exited = DispatchGroup()
    let port: Int
    private var groupID: pid_t?
    private var stopped = false

    var pathCommands: [String] {
        let log = directory.appendingPathComponent("paths.log")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var commands: [String] {
        let log = directory.appendingPathComponent("commands.log")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { $0.split(separator: " ").first.map(String.init) }
    }

    init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = ProcessInfo.processInfo.environment["RC_FTP_TEST_PROFTPD"] ?? root.appendingPathComponent(".build/ftp-test-proftpd/proftpd").path
        guard getuid() != 0, FileManager.default.isExecutableFile(atPath: binary) else {
            throw NSError(domain: "ProFTPD", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Run scripts/test.sh as a non-root user to prepare the disposable FTP daemon."])
        }
        // Foundation can shorten /private/var to /var. ProFTPD matches Directory rules against realpath.
        guard let temp = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(temp) }
        directory = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("RangeCommander-ProFTPD-\(UUID())")
        port = try LoopbackDaemon.freePort()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for folder in [remote, local] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
            try configure()
            try start(binary)
        } catch { stop(); throw error }
    }

    func connect(_ kind: String) async throws -> FTPTransferService {
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
            backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: directory.appendingPathComponent("cert.pem")))
        let location = try RemoteLocation(scheme: kind == "proftpd" ? .ftp : .ftps, host: "127.0.0.1", port: port, path: remote.path)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "fixture", password: password))
        return FTPTransferService(service: service, session: session)
    }

    var masterPID: pid_t { process.processIdentifier }
    var children: [pid_t] { LoopbackDaemon.descendants(of: process) }

    func crashMaster() throws {
        guard process.isRunning, masterPID > 1, kill(masterPID, SIGKILL) == 0,
              exited.wait(timeout: .now() + 2) == .success else { throw POSIXError(.ESRCH) }
    }

    func login() throws -> ControlSocket {
        let session = try ControlSocket(port: port)
        guard try session.reply().hasPrefix("220 "),
              try session.command("USER fixture").hasPrefix("331 "),
              try session.command("PASS " + password).hasPrefix("230 ") else { throw POSIXError(.EPROTO) }
        return session
    }

    // Bypass the client's root checks. This fixture uses single-line replies.
    final class ControlSocket {
        private let handle: FileHandle

        init(port: Int) throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0 else { throw POSIXError(.EINVAL) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = try XCTUnwrap(UInt16(exactly: port)).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        func reply() throws -> String {
            var bytes = [UInt8]()
            while bytes.count < 4096 {
                var byte: UInt8 = 0
                guard recv(handle.fileDescriptor, &byte, 1, 0) == 1 else { throw POSIXError(.ECONNRESET) }
                if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
            throw POSIXError(.EMSGSIZE)
        }

        func command(_ text: String) throws -> String {
            try handle.write(contentsOf: Data((text + "\r\n").utf8))
            return try reply()
        }

        func passivePort() throws -> Int {
            let response = try command("PASV")
            guard response.hasPrefix("227 "), let tuple = response.split(separator: "(").last?.split(separator: ")").first
            else { throw POSIXError(.EPROTO) }
            let fields = try tuple.split(separator: ",").map { try XCTUnwrap(UInt8($0)) }
            guard fields.count == 6 else { throw POSIXError(.EPROTO) }
            XCTAssertEqual(Array(fields.prefix(4)), [127, 0, 0, 1])
            return Int(fields[4]) * 256 + Int(fields[5])
        }

        func store(_ path: String, data: Data) throws -> String {
            let channel = try ControlSocket(port: passivePort())
            let response = try command("STOR " + path)
            guard response.hasPrefix("150 ") else { return response }
            try channel.handle.write(contentsOf: data)
            try channel.handle.close()
            return try reply()
        }
    }

    private func configure() throws {
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.currentDirectoryURL = directory
        openssl.arguments = ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
                             "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                             "-keyout", "key.pem", "-out", "cert.pem"]
        openssl.standardInput = FileHandle.nullDevice
        openssl.standardError = FileHandle.nullDevice
        let finished = DispatchGroup()
        finished.enter()
        openssl.terminationHandler = { _ in finished.leave() }
        try openssl.run()
        if finished.wait(timeout: .now() + 5) == .timedOut {
            if openssl.isRunning { kill(openssl.processIdentifier, SIGKILL) }
            _ = finished.wait(timeout: .now() + 1)
            throw NSError(domain: "openssl", code: 1, userInfo: [NSLocalizedDescriptionKey: "Certificate generation timed out"])
        }
        guard openssl.terminationStatus == 0 else { throw NSError(domain: "openssl", code: Int(openssl.terminationStatus)) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.path + "/key.pem")

        let group = String(cString: try XCTUnwrap(getgrgid(getgid())).pointee.gr_name)
        // Darwin crypt uses extended DES for this prefix, consuming the whole generated password.
        let hash = String(cString: try XCTUnwrap(crypt(password, "_J9.." + UUID().uuidString.prefix(4))))
        let passwd = "fixture:\(hash):\(getuid()):\(getgid())::\(remote.path):/bin/false\n"
        for (name, value) in [("passwd", passwd), ("group", "\(group):x:\(getgid()):\n")] {
            guard FileManager.default.createFile(atPath: directory.path + "/" + name, contents: Data(value.utf8),
                                                 attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        }
        let config = """
        ServerName "Range Commander test"
        ServerType standalone
        Port \(port)
        DefaultAddress 127.0.0.1
        SocketBindTight on
        UseIPv6 off
        UseReverseDNS off
        User \(NSUserName())
        Group \(group)
        PidFile \(directory.path)/proftpd.pid
        ScoreboardFile \(directory.path)/proftpd.scoreboard
        DelayTable none
        WtmpLog off
        TransferLog none
        LogFormat paths "%m %J"
        ExtendedLog \(directory.path)/paths.log READ,WRITE,DIRS paths
        LogFormat commands "%m %f"
        ExtendedLog \(directory.path)/commands.log ALL commands
        AuthOrder mod_auth_file.c
        AuthUserFile \(directory.path)/passwd
        AuthGroupFile \(directory.path)/group
        RequireValidShell off
        UseFtpUsers off
        AllowOverwrite on
        Umask 022
        TLSEngine on
        TLSRequired off
        TLSProtocol TLSv1.2 TLSv1.3
        TLSECCertificateFile \(directory.path)/cert.pem
        TLSECCertificateKeyFile \(directory.path)/key.pem
        TLSLog \(directory.path)/tls.log
        <Directory />
          <Limit ALL>
            DenyAll
          </Limit>
        </Directory>
        <Directory \(remote.path)>
          <Limit ALL>
            AllowAll
          </Limit>
        </Directory>

        """
        try config.write(to: directory.appendingPathComponent("server.conf"), atomically: true, encoding: .utf8)
    }

    private func start(_ binary: String) throws {
        let log = directory.appendingPathComponent("server.log")
        try Data().write(to: log)
        process.standardError = try FileHandle(forWritingTo: log)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-n", "-c", directory.path + "/server.conf"]
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do { try process.run() } catch { exited.leave(); throw error }
        guard masterPID > 1, masterPID != getpgrp(), getpgid(masterPID) == masterPID else {
            throw POSIXError(.EPERM)
        }
        groupID = masterPID
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            if try String(contentsOf: log, encoding: .utf8).contains("standalone mode STARTUP"),
               LoopbackDaemon.acceptsConnections(port) { return }
            usleep(10_000)
        }
        throw NSError(domain: "ProFTPD", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "Local ProFTPD not ready: " + (try String(contentsOf: log, encoding: .utf8))])
    }

    static func output(_ executable: String, _ arguments: [String]) throws -> String {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: executable)
        tool.arguments = arguments
        let pipe = Pipe()
        tool.standardOutput = pipe
        try tool.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else {
            throw NSError(domain: executable, code: Int(tool.terminationStatus))
        }
        return String(decoding: data, as: UTF8.self)
    }

    // The foreground daemon's sessions retain its private process group even
    // when launchd adopts them. Recheck membership before signalling each PID.
    private func members() throws -> [pid_t] {
        guard let groupID else { return [] }
        let table = try Self.output("/bin/ps", ["-axo", "pid=,pgid="])
        return table.split(separator: "\n").compactMap { row in
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, pid_t(fields[1]) == groupID else { return nil }
            return pid_t(fields[0])
        }
    }

    private func terminateGroup() throws {
        guard let groupID, groupID > 1, groupID != getpgrp() else { return }
        for signal in [SIGTERM, SIGKILL] {
            for pid in try members() where pid > 1 && getpgid(pid) == groupID {
                kill(pid, signal)
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while kill(-groupID, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline {
                usleep(10_000)
            }
            if kill(-groupID, 0) == -1 && errno == ESRCH { return }
        }
        let survivors = try members()
        XCTFail("ProFTPD processes survived cleanup: \(survivors)")
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        XCTAssertNoThrow(try terminateGroup())
        if process.isRunning {
            if masterPID > 1 { kill(masterPID, SIGKILL) }
            XCTAssertEqual(exited.wait(timeout: .now() + 1), .success)
        }
        XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
    }

    deinit { stop() }
}

protocol FTPCommandRecorder {
    var pathCommands: [String] { get }
    var commands: [String] { get }
    func stopServer()
}

extension FTPTestServer: FTPCommandRecorder {
    func stopServer() { stop() }
}

extension ProFTPDTestServer: FTPCommandRecorder {
    func stopServer() { stop() }
}
