import AppKit
import CryptoKit
import XCTest
@testable import RangeCommander

/// #198: F3 and Return on an FTP or SFTP file open the built-in viewer on a private download.
@MainActor
final class RemoteViewerTests: XCTestCase {
    private let writeCommands: Set<String> = ["STOR", "STOU", "APPE", "DELE", "MKD", "XMKD", "RMD", "XRMD", "RNFR", "RNTO", "SITE"]

    func testF3AndReturnOnARemoteFileOpenTheBuiltInViewer() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let fileManager = FileManager.default
            let payload = Data("remote viewer \(kind)\n".utf8)
            try payload.write(to: f.remote.appendingPathComponent("note.txt"))
            let linked = Data("linked target \(kind)\n".utf8)
            try linked.write(to: f.remote.appendingPathComponent("data.txt"))
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("alias.txt").path, withDestinationPath: "data.txt")
            let site = f.remote.appendingPathComponent("site")
            try fileManager.createDirectory(at: site, withIntermediateDirectories: false)
            try Data("page".utf8).write(to: site.appendingPathComponent("index.html"))
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("www").path, withDestinationPath: "site")
            let serverBefore = try tree(f.remote)
            let model = try await attachedModel(f)
            let panel = model.leftPanel
            let root = model.remoteViewerDirectory
            // Something else in the viewer folder is never removed.
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            let marker = root.appendingPathComponent("not-a-viewer.txt")
            try Data("keep".utf8).write(to: marker)

            var folders: [String] = []
            for (label, open) in [("F3", { model.previewSelection() }), ("Return", { model.openSelection() })] {
                try select("note.txt", in: panel)
                open()
                XCTAssertNil(model.errorMessage, "\(kind) \(label)")
                let viewer = try XCTUnwrap(model.viewers.last, "\(kind) \(label)")
                try await awaitLoaded(viewer)
                guard case .text(let text) = viewer.state else { return XCTFail("\(kind) \(label): \(viewer.state)") }
                XCTAssertEqual(text.value, String(decoding: payload, as: UTF8.self), "\(kind) \(label)")
                XCTAssertEqual(viewer.entry.url, try XCTUnwrap(panel.entries.first { $0.name == "note.txt" }).url)

                let folder = try XCTUnwrap(viewerFolders(in: root).first, "\(kind) \(label)")
                XCTAssertNotNil(UUID(uuidString: folder.lastPathComponent), "\(kind) \(label): \(folder.lastPathComponent)")
                folders.append(folder.lastPathComponent)
                let file = folder.appendingPathComponent("note.txt")
                XCTAssertEqual(try permissions(root), 0o700, kind)
                XCTAssertEqual(try permissions(folder), 0o700, kind)
                XCTAssertEqual(try permissions(file), 0o600, kind)
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: file)), SHA256.hash(data: payload), kind)

                model.closeViewer(id: viewer.id)
                XCTAssertFalse(fileManager.fileExists(atPath: folder.path), "\(kind) \(label): the viewer's folder is removed")
                XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path), [marker.lastPathComponent], kind)
            }
            XCTAssertNotEqual(folders.first, folders.last, "\(kind): every viewer gets its own unpredictable folder")

            // A selected link to a file is read as its target (#190); a link to a folder is refused.
            try select("alias.txt", in: panel)
            model.previewSelection()
            try await awaitState(of: model, description: "\(kind) link viewer") { model.viewers.count == 1 }
            let linkViewer = try XCTUnwrap(model.viewers.last)
            try await awaitLoaded(linkViewer)
            guard case .text(let linkText) = linkViewer.state else { return XCTFail("\(kind) link: \(linkViewer.state)") }
            XCTAssertEqual(linkText.value, String(decoding: linked, as: UTF8.self), kind)
            model.closeViewer(id: linkViewer.id)

            try select("www", in: panel)
            model.previewSelection()
            try await awaitState(of: model, description: "\(kind) folder link refused") { model.errorMessage != nil }
            XCTAssertEqual(model.errorMessage, L10n.string("remote.link.targetIsFolder", "www"), kind)
            XCTAssertTrue(model.viewers.isEmpty, kind)
            model.presentError(nil)

            try select("site", in: panel)
            model.previewSelection()
            XCTAssertEqual(model.errorMessage, L10n.string("viewer.remote.folder", "site"), kind)
            XCTAssertTrue(model.viewers.isEmpty, kind)
            model.presentError(nil)
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path), [marker.lastPathComponent], kind)

            // Return on a folder and on a link to a folder still navigates the panel (#190).
            let start = panel.directory
            try select("www", in: panel)
            model.openSelection()
            try await awaitState(of: panel, description: "\(kind) folder link") { !panel.isLoading }
            XCTAssertEqual(panel.entries.map(\.name), ["index.html"], kind)
            panel.goParent()
            try await awaitState(of: panel, description: "\(kind) parent") { !panel.isLoading }
            XCTAssertEqual(panel.directory, start, kind)
            XCTAssertEqual(panel.selectedEntries.map(\.name), ["www"], "\(kind): going up selects the link just left (#202)")
            try select("site", in: panel)
            model.openSelection()
            try await awaitState(of: panel, description: "\(kind) folder") { !panel.isLoading }
            XCTAssertEqual(panel.entries.map(\.name), ["index.html"], kind)
            XCTAssertTrue(model.viewers.isEmpty, kind)

            XCTAssertEqual(try tree(f.remote), serverBefore, "\(kind): nothing is written to the server")
            if let ftp = f.ftp { XCTAssertTrue(Set(ftp.commands).isDisjoint(with: writeCommands), "\(ftp.commands)") }
        }
    }

    /// Closing the window during the download cancels it, leaves no file, and the FTP
    /// session logs in again for its next request (#197).
    func testClosingTheViewerDuringTheDownloadRemovesItsFileAndKeepsTheFTPConnection() async throws {
        let f = try await fixture("ftp", slow: true); defer { f.stop() }
        let payload = Data(repeating: 0x5a, count: 8 * 1024 * 1024)
        try payload.write(to: f.remote.appendingPathComponent("large.bin"))
        let small = Data("after cancel".utf8)
        try small.write(to: f.remote.appendingPathComponent("small.txt"))
        let model = try await attachedModel(f)
        let panel = model.leftPanel
        let root = model.remoteViewerDirectory

        try select("large.bin", in: panel)
        model.previewSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        XCTAssertEqual(viewer.download?.total, Int64(payload.count))
        try await awaitState(of: viewer, description: "download progress", timeout: 10) { (viewer.download?.received ?? 0) > 0 }
        if case .loading = viewer.state {} else { XCTFail("The download must still run: \(viewer.state)") }
        model.closeViewer(id: viewer.id)
        try await awaitFileSystem("no viewer file is left") { try self.viewerFolders(in: root).isEmpty }

        panel.load()
        try await awaitState(of: panel, description: "listing after cancel", timeout: 10) { !panel.isLoading }
        XCTAssertNil(panel.loadError)
        try select("small.txt", in: panel)
        model.previewSelection()
        let next = try XCTUnwrap(model.viewers.last)
        try await awaitLoaded(next)
        guard case .text(let text) = next.state else { return XCTFail("\(next.state)") }
        XCTAssertEqual(text.value, "after cancel")
        model.closeViewer(id: next.id)
        XCTAssertTrue(try viewerFolders(in: root).isEmpty)
    }

    /// The viewer leaves no file behind at once. A server that stays stopped cannot answer the
    /// cancelled download's close: the session closes after the drain bound (#217), and the
    /// panel shows it without loading again (Audit #198).
    func testClosingTheViewerDuringAnSFTPDownloadRemovesItsFile() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let server = try XCTUnwrap(f.sftp)
        try Data(repeating: 0x41, count: 8 * 1024 * 1024).write(to: f.remote.appendingPathComponent("large.bin"))
        let model = try await attachedModel(f)
        let panel = model.leftPanel
        let root = model.remoteViewerDirectory

        try select("large.bin", in: panel)
        // The server stops answering, so the download is certainly still running when the window closes.
        server.pauseChildren()
        model.previewSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        try await awaitFileSystem("download started") { try self.viewerFolders(in: root).count == 1 }
        model.closeViewer(id: viewer.id)
        try await awaitFileSystem("no viewer file is left", timeout: 1) { try self.viewerFolders(in: root).isEmpty }
        // Without loading the panel again: the closed session itself reports the disconnection.
        try await awaitState(of: panel, description: "disconnection shown", timeout: 10) { !panel.isSFTPConnected }
        server.resumeChildren()
        XCTAssertEqual(panel.loadError, L10n.string("sftp.error.notConnected"))

        let service = try XCTUnwrap(f.sftpService)
        do {
            _ = try await service.listing(directory: server.remote.path)
            XCTFail("A session that could not drain is closed")
        } catch {
            XCTAssertEqual(error as? SFTPConnectionError, .notConnected)
        }
    }

    /// When the server answers the cancelled download's close in time, the session stays (#217):
    /// the viewer's file is gone at once, and the panel lists and opens the next file without a new login.
    func testClosingTheViewerDuringAnSFTPDownloadKeepsTheSessionThatClosesCleanly() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let server = try XCTUnwrap(f.sftp)
        try Data(repeating: 0x41, count: 8 * 1024 * 1024).write(to: f.remote.appendingPathComponent("large.bin"))
        try Data("after cancel".utf8).write(to: f.remote.appendingPathComponent("small.txt"))
        let model = try await attachedModel(f)
        let panel = model.leftPanel
        let root = model.remoteViewerDirectory
        let logins = try await server.settledLoginCount()

        try select("large.bin", in: panel)
        server.pauseChildren()
        model.previewSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        try await awaitFileSystem("download started") { try self.viewerFolders(in: root).count == 1 }
        model.closeViewer(id: viewer.id)
        try await awaitFileSystem("no viewer file is left", timeout: 1) { try self.viewerFolders(in: root).isEmpty }
        server.resumeChildren()

        panel.load()
        try await awaitState(of: panel, description: "listing after cancel", timeout: 10) { !panel.isLoading }
        XCTAssertTrue(panel.isSFTPConnected)
        XCTAssertNil(panel.loadError)
        let connected = await f.sftpService?.isConnected
        XCTAssertEqual(connected, true)
        try select("small.txt", in: panel)
        model.previewSelection()
        let next = try XCTUnwrap(model.viewers.last)
        try await awaitLoaded(next)
        guard case .text(let text) = next.state else { return XCTFail("\(next.state)") }
        XCTAssertEqual(text.value, "after cancel")
        model.closeViewer(id: next.id)
        XCTAssertTrue(try viewerFolders(in: root).isEmpty)
        XCTAssertEqual(server.loginCount, logins, "No new login")
    }

    /// Quitting while a download still runs also removes its partial file and the viewer's folder (Audit #198).
    func testQuittingDuringADownloadRemovesItsPartialFileAndFolder() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let server = try XCTUnwrap(f.sftp)
        try Data(repeating: 0x41, count: 8 * 1024 * 1024).write(to: f.remote.appendingPathComponent("large.bin"))
        let model = try await attachedModel(f)
        let root = model.remoteViewerDirectory

        try select("large.bin", in: model.leftPanel)
        server.pauseChildren()
        defer { server.resumeChildren() }
        model.previewSelection()
        // The download has created its hidden file and waits for the paused server.
        try await awaitFileSystem("partial download file") {
            guard let folder = try self.viewerFolders(in: root).first else { return false }
            return try !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty
        }
        model.discardRemoteViewerFiles()
        XCTAssertEqual(try viewerFolders(in: root), [], "The viewer's folder is gone at once")
    }

    /// The download is published when the window closes: the loader still removes it (tester #198).
    func testClosingTheViewerAfterTheDownloadWasPublishedRemovesIt() async throws {
        let backend = ViewerFTPBackend(payload: Data("published".utf8), returnsAfterCancellation: true)
        let model = try await fakeModel(backend: backend, entries: [
            RemoteEntry(name: "a.txt", isDirectory: false, size: 9, modified: nil, isRegularFile: true),
        ])
        let root = model.remoteViewerDirectory
        try select("a.txt", in: model.leftPanel)
        model.previewSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        try await awaitFileSystem("published download") {
            try self.viewerFolders(in: root).contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("a.txt").path) }
        }
        model.closeViewer(id: viewer.id)
        try await awaitFileSystem("no viewer file is left") { try self.viewerFolders(in: root).isEmpty }
        model.discardRemoteViewerFiles()
        XCTAssertEqual(try viewerFolders(in: root), [])
    }

    func testAFileAboveTheLimitIsDownloadedOnlyAfterTheUserAgrees() async throws {
        let backend = ViewerFTPBackend(payload: Data("large".utf8))
        let model = try await fakeModel(backend: backend, entries: [
            RemoteEntry(name: "large.bin", isDirectory: false, size: AppModel.remoteViewerSizeLimit + 1, modified: nil, isRegularFile: true),
            RemoteEntry(name: "small.txt", isDirectory: false, size: 5, modified: nil, isRegularFile: true),
        ])
        let panel = model.leftPanel
        var prompts: [NSAlert] = []
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        let original = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0); return answer }
        defer { AppModel.runPrompt = original }

        try select("large.bin", in: panel)
        model.previewSelection()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts.first?.messageText, L10n.string("viewer.remote.largeTitle", "large.bin"))
        XCTAssertTrue(model.viewers.isEmpty)
        XCTAssertEqual(backend.downloads, 0, "Declining downloads nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.remoteViewerDirectory.path))

        answer = .alertFirstButtonReturn
        model.previewSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        try await awaitLoaded(viewer)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(backend.downloads, 1)
        model.closeViewer(id: viewer.id)

        try select("small.txt", in: panel)
        model.openSelection()
        XCTAssertEqual(prompts.count, 2, "A file within the limit opens without asking")
        let small = try XCTUnwrap(model.viewers.last)
        try await awaitLoaded(small)
        model.closeViewer(id: small.id)
        XCTAssertTrue(try viewerFolders(in: model.remoteViewerDirectory).isEmpty)
    }

    func testQuittingRemovesEveryViewersFileButNotAnItemPutInItsPlace() async throws {
        let backend = ViewerFTPBackend(payload: Data("downloaded".utf8))
        let model = try await fakeModel(backend: backend, entries: [
            RemoteEntry(name: "a.txt", isDirectory: false, size: 10, modified: nil, isRegularFile: true),
            RemoteEntry(name: "b.txt", isDirectory: false, size: 10, modified: nil, isRegularFile: true),
        ])
        let panel = model.leftPanel
        for name in ["a.txt", "b.txt"] {
            try select(name, in: panel)
            model.previewSelection()
            try await awaitLoaded(try XCTUnwrap(model.viewers.last))
        }
        let root = model.remoteViewerDirectory
        let folders = try viewerFolders(in: root)
        XCTAssertEqual(folders.count, 2)
        let substitutedFolder = try XCTUnwrap(folders.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("a.txt").path) })
        let substituted = substitutedFolder.appendingPathComponent("a.txt")
        let other = try XCTUnwrap(folders.first { $0.path != substitutedFolder.path })
        // Another file now has the downloaded file's path: it is not the viewer's to delete.
        try FileManager.default.removeItem(at: substituted)
        try Data("someone else's".utf8).write(to: substituted)

        let delegate = AppQuitDelegate()
        delegate.model = model
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        XCTAssertEqual(try Data(contentsOf: substituted), Data("someone else's".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(try viewerFolders(in: root).map(\.path), [substitutedFolder.path])
        XCTAssertEqual(backend.downloads, 2)
    }

    // MARK: - Fixtures

    private struct Fixture {
        let remote: URL
        let ftp: FTPTestServer?
        let sftp: SFTPTestServer?
        let ftpService: FTPConnectionService?
        let ftpSession: RemoteSession?
        let sftpService: SFTPConnectionService?
        func stop() { ftp?.stop(); sftp?.stop() }
    }

    private func fixture(_ kind: String, slow: Bool = false) async throws -> Fixture {
        if kind == "sftp" {
            let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil)
            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          password: "range-commander-synthetic-password", trustedHostKey: server.hostKey,
                                          rootPath: server.remote.path)
            } catch { server.stop(); throw error }
            return Fixture(remote: server.remote, ftp: nil, sftp: server, ftpService: nil, ftpSession: nil, sftpService: service)
        }
        let server = try FTPTestServer(payload: Data("seed".utf8), slow: slow, deadline: 20)
        try server.start()
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        return Fixture(remote: server.remote, ftp: server, sftp: nil, ftpService: service, ftpSession: session, sftpService: nil)
    }

    private func isolatedModel() throws -> AppModel {
        let defaults = try isolatedTestDefaults().defaults
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-RemoteViewerTests-\(UUID().uuidString)")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(userDefaults: defaults)
        model.remoteViewerDirectory = root
        return model
    }

    private func attachedModel(_ f: Fixture) async throws -> AppModel {
        let model = try isolatedModel()
        let panel = model.leftPanel
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        if let service = f.sftpService, let server = f.sftp {
            panel.attachSFTP(service: service, location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port,
                                                                             path: server.remote.path))
        } else if let service = f.ftpService, let session = f.ftpSession {
            panel.attachFTPReadOnly(service: service, location: session.location, session: session)
        }
        try await awaitState(of: panel, description: "remote listing") { !panel.isLoading }
        model.activate(.left)
        return model
    }

    private func fakeModel(backend: ViewerFTPBackend, entries: [RemoteEntry]) async throws -> AppModel {
        let model = try isolatedModel()
        let panel = model.leftPanel
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        let location = try RemoteLocation(scheme: .ftp, host: "viewer.example.test")
        panel.attachFTPReadOnly(service: FTPConnectionService(backend: backend), location: location,
                                session: RemoteSession(location: location), initialEntries: RemoteListing(entries: entries))
        model.activate(.left)
        return model
    }

    private func select(_ name: String, in panel: PanelModel) throws {
        let entry = try XCTUnwrap(panel.entries.first { $0.name == name }, name)
        panel.selection = [entry.id]
    }

    private func awaitLoaded(_ viewer: ContentViewerModel, timeout: TimeInterval = 10) async throws {
        try await awaitState(of: viewer, description: "viewer loaded", timeout: timeout) {
            if case .loading = viewer.state { return false }
            return true
        }
    }

    private func awaitFileSystem(_ description: String, timeout: TimeInterval = 5,
                                 _ condition: @escaping () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(description)")
    }

    private func viewerFolders(in root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
    }

    private func permissions(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mode & 0o7777
    }

    private func tree(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(atPath: root.path))
        for case let relative as String in enumerator {
            let url = root.appendingPathComponent(relative)
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
                result[relative] = "link:" + target
            } else if (try RemoteTransferEngine.localInfo(url)).isDirectory {
                result[relative] = "directory"
            } else {
                result[relative] = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            }
        }
        return result
    }
}

/// Writes its payload for every download and counts them; never touches a server.
/// `returnsAfterCancellation` then waits for the request to be cancelled and still succeeds,
/// as a real backend does once its download is published.
private final class ViewerFTPBackend: FTPTransportBackend, @unchecked Sendable {
    private let payload: Data
    private let returnsAfterCancellation: Bool
    private let lock = NSLock()
    private var count = 0
    var downloads: Int { lock.withLock { count } }

    init(payload: Data, returnsAfterCancellation: Bool = false) {
        self.payload = payload
        self.returnsAfterCancellation = returnsAfterCancellation
    }

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }
    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { [] }
    var quarantine: FileQuarantineSource { .test }
    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult {
        lock.withLock { count += 1 }
        try payload.write(to: localURL, options: .withoutOverwriting)
        if returnsAfterCancellation {
            let deadline = Date().addingTimeInterval(5)
            while !Task.isCancelled, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        }
        return TransferResult(destination: localURL, byteCount: Int64(payload.count))
    }
    func disconnect(_ session: RemoteSession) async {}
}
