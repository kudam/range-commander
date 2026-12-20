import AppKit
import CryptoKit
import XCTest
@testable import RangeCommander

/// #219: F4 on one file in an FTP/FTPS/SFTP panel edits a private copy and uploads it back
/// only after the user confirms. Tests change the copy directly and never start an editor.
@MainActor
final class RemoteEditTests: XCTestCase {
    private let fakeEditor = "/Applications/RangeCommanderTestEditor.app"

    override func setUp() async throws {
        RemoteEditWatcher.delay = 0.05
    }

    private func addEdit(to model: AppModel, scheme: RemoteProtocol, port: Int, user: String = "alice",
                         current: RemoteEntry? = nil) throws -> RemoteEditSession {
        let location = try RemoteLocation(scheme: scheme, host: "127.0.0.1", port: port)
        let session = RemoteEditSession(name: "index.html", remotePath: "/index.html", location: location,
                                        service: RenamedEditService(sibling: "other.html", current: current),
                                        file: RemoteViewerFile(root: try temporaryDirectory()), total: nil,
                                        account: .username(Data(user.utf8)))
        model.addRemoteEdit(session)
        return session
    }

    func testEditLabelsSeparatePorts() throws {
        let model = try isolatedModel()
        let first = try addEdit(to: model, scheme: .ftp, port: 2121)
        XCTAssertEqual(first.serverPath, "127.0.0.1:/index.html")
        let second = try addEdit(to: model, scheme: .ftp, port: 2122)
        XCTAssertNotEqual(first.serverPath, second.serverPath)
        var messages: [String] = []
        let previous = AppModel.runPrompt
        AppModel.runPrompt = { messages.append($0.informativeText); return .alertFirstButtonReturn }
        defer { AppModel.runPrompt = previous }

        for (session, port) in [(first, 2121), (second, 2122)] {
            let base = "ftp://127.0.0.1:\(port)"
            let target = base + "/index.html"
            XCTAssertEqual(session.serverPath, target)
            XCTAssertEqual(session.serverForm(of: "/other.html"), base + "/other.html")
            XCTAssertEqual(session.rowMessage, L10n.string("edit.remote.downloading", target))
            let copy = try temporaryDirectory().appendingPathComponent(session.name)
            try Data("original".utf8).write(to: copy)
            session.didDownload(to: copy, server: RemoteEntry(name: session.name, isDirectory: false, size: 8, modified: nil),
                                copy: try XCTUnwrap(RemoteEditCopyState.capture(at: copy)))
            XCTAssertEqual(session.rowMessage, L10n.string("edit.remote.editing", session.name, target))
            try Data("edited".utf8).write(to: copy)
            session.evaluateLocalCopy()
            XCTAssertEqual(session.rowMessage, L10n.string("edit.remote.question", session.name, target))
            model.closeRemoteEdit(session)
            XCTAssertEqual(messages.last, L10n.string("edit.remote.discardMessage", target))
            session.phase = .failed("offline")
            XCTAssertEqual(session.rowMessage, target + " — offline")
        }
    }

    func testEditLabelsSeparateProtocolsAndAccounts() throws {
        let model = try isolatedModel()
        let ftp = try addEdit(to: model, scheme: .ftp, port: 21)
        let sftp = try addEdit(to: model, scheme: .sftp, port: 22)
        XCTAssertEqual(ftp.serverPath, "ftp://127.0.0.1:21/index.html")
        XCTAssertEqual(sftp.serverPath, "sftp://127.0.0.1:22/index.html")
        let bob = try addEdit(to: model, scheme: .ftp, port: 21, user: "bob")
        let alice = "ftp://alice@127.0.0.1:21/index.html"
        XCTAssertEqual(ftp.serverPath, alice)
        XCTAssertEqual(bob.serverPath, "ftp://bob@127.0.0.1:21/index.html")
        XCTAssertEqual(sftp.serverPath, "sftp://127.0.0.1:22/index.html")
        let another = try addEdit(to: model, scheme: .ftp, port: 21)
        XCTAssertEqual(ftp.serverPath, L10n.string("edit.remote.connection", alice, 1))
        XCTAssertEqual(another.serverPath, L10n.string("edit.remote.connection", alice, 2))
        model.closeRemoteEdit(another)
        model.closeRemoteEdit(bob)
        model.closeRemoteEdit(sftp)
        XCTAssertEqual(ftp.serverPath, "127.0.0.1:/index.html")
    }

    /// #272: an edit keeps its connection number after an earlier edit on the account ends, so
    /// its stored note or error and its live texts name the same connection.
    func testConnectionNumbersStayAfterAnotherEditEnds() async throws {
        let model = try isolatedModel()
        let folder = RemoteEntry(name: "index.html", isDirectory: true, size: nil, modified: nil)
        let sessions = try (0..<3).map { _ in try addEdit(to: model, scheme: .ftp, port: 21, current: folder) }
        let alice = "alice@127.0.0.1:/index.html"
        var prompts: [NSAlert] = []
        let previous = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
        defer { AppModel.runPrompt = previous }
        for (index, session) in sessions.enumerated() {
            XCTAssertEqual(session.serverPath, L10n.string("edit.remote.connection", alice, index + 1))
            let copy = try temporaryDirectory().appendingPathComponent(session.name)
            try Data("original".utf8).write(to: copy)
            session.didDownload(to: copy, server: RemoteEntry(name: session.name, isDirectory: false, size: 8, modified: nil),
                                copy: try XCTUnwrap(RemoteEditCopyState.capture(at: copy)))
        }
        let (first, noted, failed) = (sessions[0], sessions[1], sessions[2])
        noted.didUpload(try XCTUnwrap(RemoteEditCopyState.capture(at: try XCTUnwrap(noted.localURL))),
                        server: nil, requestedPermissions: nil, timeConfirmed: false, timeRefused: true)
        let failedCopy = try XCTUnwrap(failed.localURL)
        try Data("edited".utf8).write(to: failedCopy)
        failed.evaluateLocalCopy()
        model.uploadRemoteEdit(failed)
        await failed.task?.value
        let note = try XCTUnwrap(noted.note)
        guard case .failed(let reason) = failed.phase else { return XCTFail("\(failed.phase)") }

        XCTAssertTrue(prompts.isEmpty)
        model.closeRemoteEdit(first)
        XCTAssertEqual(model.remoteEdits.count, 2)
        let notedTarget = L10n.string("edit.remote.connection", alice, 2)
        let failedTarget = L10n.string("edit.remote.connection", alice, 3)
        XCTAssertTrue(note.contains(notedTarget), note)
        XCTAssertEqual(noted.serverPath, notedTarget)
        XCTAssertEqual(noted.rowMessage, L10n.string("edit.remote.editing", noted.name, notedTarget))
        XCTAssertEqual(reason, RemoteEditError.notReplaceable(failedTarget, failedCopy.path).localizedDescription)
        XCTAssertEqual(failed.serverPath, failedTarget)
        XCTAssertEqual(failed.serverForm(of: "/other.html"),
                       L10n.string("edit.remote.connection", "alice@127.0.0.1:/other.html", 3))
        XCTAssertEqual(failed.rowMessage, reason)
        model.closeRemoteEdit(failed)
        XCTAssertEqual(prompts.map(\.informativeText), [L10n.string("edit.remote.discardMessage", failedTarget)])
        XCTAssertEqual(model.remoteEdits.count, 2, "Cancel keeps the failed edit")
    }

    func testF4SeparatesFTPAccountsOnOneServer() async throws {
        let server = try FTPTestServer(payload: Data(), userRoots: true, deadline: 20)
        try server.start()
        defer { server.stopServer() }
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test))
        let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port)
        let model = try isolatedModel()
        for (panel, user) in [(model.leftPanel, "alice"), (model.rightPanel, "bob")] {
            let root = server.remote.appendingPathComponent(user)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data(user.utf8).write(to: root.appendingPathComponent("index.html"))
            let session = try await service.connect(to: location, credentials: SessionCredentials(username: user, password: "test"))
            try await awaitState(of: panel, description: "local") { !panel.isLoading }
            panel.attachFTPReadOnly(service: service, location: location, session: session)
            try await awaitState(of: panel, description: user) { !panel.isLoading }
        }
        try await checkAccounts(model, first: server.remote.appendingPathComponent("alice/index.html"),
                                second: server.remote.appendingPathComponent("bob/index.html"))
    }

    func testF4SeparatesSFTPAccountsOnOneServer() async throws {
        let f = try await fixture("sftp")
        defer { f.stop() }
        let server = try XCTUnwrap(f.sftp)
        let a = try XCTUnwrap(f.sftpService)
        let b = SFTPConnectionService(quarantine: .test)
        try await b.connect(host: "127.0.0.1", port: server.port, username: server.username,
                            password: "range-commander-synthetic-password", trustedHostKey: server.hostKey,
                            rootPath: server.remote.path)
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: f.remote.path)
        let file = f.remote.appendingPathComponent("index.html")
        try Data("alice".utf8).write(to: file)
        // The fixture has one OS login. Simulate two account names at attachment and
        // switch the file at the shared path between the two real OpenSSH downloads.
        let model = try isolatedModel()
        for (panel, service, user) in [(model.leftPanel, a, "alice"), (model.rightPanel, b, "bob")] {
            try await awaitState(of: panel, description: "local") { !panel.isLoading }
            panel.attachSFTP(service: service, location: location, username: user)
            try await awaitState(of: panel, description: user) { !panel.isLoading }
        }
        let saved = f.remote.appendingPathComponent("saved-alice")
        try await checkAccounts(model, first: saved, second: file, disconnect: a)
        await b.disconnect()
    }

    private func checkAccounts(_ model: AppModel, first: URL, second: URL,
                               disconnect: SFTPConnectionService? = nil) async throws {
        var opened: [URL] = []
        model.editorOpener = { file, _, _ in opened.append(file) }
        let previous = AppModel.runPrompt
        var prompts: [NSAlert] = []
        AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
        defer { AppModel.runPrompt = previous }
        model.activate(.left)
        let a = try await startEditing("index.html", in: model)
        let copyA = try XCTUnwrap(a.localURL)
        let target = "127.0.0.1:" + a.remotePath
        XCTAssertEqual(a.serverPath, target)
        XCTAssertEqual(try Data(contentsOf: copyA), Data("alice".utf8))
        try Data("pending".utf8).write(to: copyA)
        try await awaitState(of: a, description: "pending A") { a.phase == .changed }
        if disconnect != nil {
            try FileManager.default.moveItem(at: second, to: first)
            try Data("bob".utf8).write(to: second)
        }
        model.activate(.right)
        try select("index.html", in: model.active)
        model.performFileCommand(.edit)
        XCTAssertEqual(model.remoteEdits.count, 2)
        guard model.remoteEdits.count == 2 else { return }
        let b = model.remoteEdits[1]
        try await awaitState(of: b, description: "download B") { b.phase == .editing }
        let copyB = try XCTUnwrap(b.localURL)
        XCTAssertNotEqual(copyA, copyB)
        XCTAssertEqual(try Data(contentsOf: copyB), Data("bob".utf8))
        XCTAssertEqual(a.serverPath, "alice@" + target)
        XCTAssertEqual(b.serverPath, "bob@" + target)
        XCTAssertEqual(a.rowMessage, L10n.string("edit.remote.question", "index.html", "alice@" + target))
        XCTAssertEqual(b.rowMessage, L10n.string("edit.remote.editing", "index.html", "bob@" + target))
        model.activate(.left)
        try select("index.html", in: model.active)
        model.performFileCommand(.edit)
        XCTAssertEqual(model.remoteEdits.count, 2)
        XCTAssertEqual(opened, [copyA, copyB, copyA])
        try Data("new bob".utf8).write(to: copyB)
        try await awaitState(of: b, description: "pending B") { b.phase == .changed }
        XCTAssertEqual(b.rowMessage, L10n.string("edit.remote.question", "index.html", "bob@" + target))
        await disconnect?.disconnect()
        try Data("changed elsewhere".utf8).write(to: second)
        model.uploadRemoteEdit(b)
        try await awaitState(of: b, description: "cancel overwrite") { b.phase == .changed }
        XCTAssertEqual(prompts.last?.messageText, L10n.string("edit.remote.changedTitle", "bob@" + target))
        let moved = second.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: second, to: moved)
        model.uploadRemoteEdit(b)
        try await awaitState(of: b, description: "cancel recreate") { b.phase == .changed }
        XCTAssertEqual(prompts.last?.messageText, L10n.string("edit.remote.missingTitle", "bob@" + target))
        try FileManager.default.moveItem(at: moved, to: second)
        AppModel.runPrompt = { prompts.append($0); return .alertSecondButtonReturn }
        model.uploadRemoteEdit(b)
        try await awaitState(of: b, description: "upload B", timeout: 15) { b.phase == .editing }
        XCTAssertEqual(try Data(contentsOf: second), Data("new bob".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("alice".utf8))
        XCTAssertEqual(try Data(contentsOf: copyA), Data("pending".utf8))
        XCTAssertEqual(a.phase, .changed)
        AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
        model.closeRemoteEdit(a)
        XCTAssertTrue(prompts.last?.informativeText.contains("alice@" + target) == true)
        model.closeRemoteEdit(b)
        XCTAssertEqual(a.serverPath, target)
    }

    func testF4ReopensOnlyWithinTheSameConnection() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind)
            defer { f.stop() }
            try await checkConnections(f, user: f.sftp?.username ?? "user", scenario: .reconnect)
        }
    }

    func testF4AfterRootChange() async throws {
        let server = try FTPTestServer(payload: Data(), userRoots: true, deadline: 20)
        try server.start()
        defer { server.stopServer() }
        let root = server.remote.appendingPathComponent("alice")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test))
        let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "alice", password: "test"))
        let f = Fixture(remote: root, ftp: server, sftp: nil, ftpService: service, ftpSession: session, sftpService: nil)
        try await checkConnections(f, user: "alice", scenario: .changedRoot)
    }

    func testF4WithTwoLiveConnections() async throws {
        let f = try await fixture("ftp")
        defer { f.stop() }
        try await checkConnections(f, user: "user", scenario: .concurrent)
    }

    private enum Scenario { case reconnect, changedRoot, concurrent }

    private func checkConnections(_ f: Fixture, user: String, scenario: Scenario) async throws {
        let file = f.remote.appendingPathComponent("index.html")
        let previousRoot = f.remote.deletingLastPathComponent().appendingPathComponent("alice-previous")
        try Data("old root".utf8).write(to: file)
        let model = try isolatedModel()
        var opened: [URL] = [], revealed: [URL] = []
        model.editorOpener = { file, _, _ in opened.append(file) }
        model.fileRevealer = { revealed.append($0) }
        var prompts: [String] = []
        let previous = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0.messageText); return .alertFirstButtonReturn }
        defer { AppModel.runPrompt = previous }

        func attach(_ panel: PanelModel, first: Bool) async throws {
            try await awaitState(of: panel, description: "local") { !panel.isLoading }
            if let server = f.sftp {
                let service = first ? try XCTUnwrap(f.sftpService) : SFTPConnectionService(quarantine: .test)
                if !first {
                    try await service.connect(host: "127.0.0.1", port: server.port, username: user,
                                              password: "range-commander-synthetic-password", trustedHostKey: server.hostKey,
                                              rootPath: server.remote.path)
                }
                let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: f.remote.path)
                panel.attachSFTP(service: service, location: location, username: user)
            } else {
                let service = try XCTUnwrap(f.ftpService)
                var session = try XCTUnwrap(f.ftpSession)
                if !first {
                    session = try await service.connect(to: session.location, credentials: SessionCredentials(username: user, password: "test"))
                }
                panel.attachFTPReadOnly(service: service, location: session.location, session: session)
            }
            try await awaitState(of: panel, description: "remote listing") { !panel.isLoading }
        }

        func disconnect(_ panel: PanelModel) async {
            if let service = panel.sftpServiceHandle { await service.disconnect() }
            if let session = panel.ftpSessionHandle { await f.ftpService?.disconnect(session) }
            panel.detachRemote()
        }

        try await attach(model.leftPanel, first: true)
        model.activate(.left)
        let a = try await startEditing("index.html", in: model)
        let copyA = try XCTUnwrap(a.localURL)
        XCTAssertEqual(try Data(contentsOf: copyA), Data("old root".utf8))
        try Data("pending".utf8).write(to: copyA)
        try await awaitState(of: a, description: "pending A") { a.phase == .changed }
        if scenario != .concurrent { await disconnect(model.leftPanel) }
        if scenario == .changedRoot {
            try FileManager.default.moveItem(at: f.remote, to: previousRoot)
            try FileManager.default.createDirectory(at: f.remote, withIntermediateDirectories: false)
            try Data("new root".utf8).write(to: file)
        }
        try await attach(model.rightPanel, first: false)
        model.activate(.right)
        try select("index.html", in: model.active)
        model.performFileCommand(.edit)
        XCTAssertEqual(model.remoteEdits.count, 2, a.location.scheme.rawValue)
        guard model.remoteEdits.count == 2 else {
            await disconnect(model.rightPanel)
            if scenario == .concurrent { await disconnect(model.leftPanel) }
            return
        }
        let b = model.remoteEdits[1]
        try await awaitState(of: b, description: "download B") { b.phase == .editing }
        let copyB = try XCTUnwrap(b.localURL)
        XCTAssertNotEqual(copyA, copyB)
        XCTAssertEqual(opened, [copyA, copyB])
        let current = Data((scenario == .changedRoot ? "new root" : "old root").utf8)
        XCTAssertEqual(try Data(contentsOf: copyB), current)
        let prefix = user + "@127.0.0.1:"
        let targetA = L10n.string("edit.remote.connection", prefix + a.remotePath, 1)
        let targetB = L10n.string("edit.remote.connection", prefix + b.remotePath, 2)
        XCTAssertNotEqual(targetA, targetB)
        XCTAssertEqual(a.serverPath, targetA)
        XCTAssertEqual(b.serverPath, targetB)
        XCTAssertEqual(b.serverForm(of: "/other"), L10n.string("edit.remote.connection", prefix + "/other", 2))
        XCTAssertEqual(a.rowMessage, L10n.string("edit.remote.question", "index.html", targetA))
        XCTAssertEqual(b.rowMessage, L10n.string("edit.remote.editing", "index.html", targetB))

        if scenario == .concurrent {
            try Data("changed elsewhere".utf8).write(to: file)
            model.uploadRemoteEdit(a)
            try await awaitState(of: a, description: "cancel overwrite") { a.phase == .changed }
            XCTAssertEqual(prompts, [L10n.string("edit.remote.changedTitle", targetA)])
            XCTAssertEqual(try Data(contentsOf: file), Data("changed elsewhere".utf8))
            XCTAssertEqual(try Data(contentsOf: copyB), current)
            await disconnect(model.leftPanel)
        } else {
            model.uploadRemoteEdit(a)
            try await awaitState(of: a, description: "closed connection", timeout: 15) {
                if case .failed = a.phase { return true }
                return false
            }
            XCTAssertTrue(a.canUpload)
            XCTAssertEqual(try Data(contentsOf: file), current)
            XCTAssertEqual(try Data(contentsOf: copyA), Data("pending".utf8))
            model.revealRemoteEditCopy(a)
            XCTAssertEqual(revealed, [copyA])
            try Data("uploaded".utf8).write(to: copyB)
            try await awaitState(of: b, description: "pending B") { b.phase == .changed }
            XCTAssertEqual(b.rowMessage, L10n.string("edit.remote.question", "index.html", targetB))
            model.uploadRemoteEdit(b)
            try await awaitState(of: b, description: "upload B", timeout: 15) { b.phase == .editing }
            XCTAssertTrue(prompts.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), Data("uploaded".utf8))
            XCTAssertEqual(try Data(contentsOf: copyB), Data("uploaded".utf8))
            if scenario == .changedRoot {
                XCTAssertEqual(try Data(contentsOf: previousRoot.appendingPathComponent("index.html")), Data("old root".utf8))
            }
        }
        XCTAssertEqual(try Data(contentsOf: copyA), Data("pending".utf8))
        try select("index.html", in: model.active)
        model.performFileCommand(.edit)
        XCTAssertEqual(model.remoteEdits.count, 2)
        XCTAssertEqual(opened, [copyA, copyB, copyB])
        await disconnect(model.rightPanel)
    }

    /// Enablement comes from the listing only (#187): one regular file in a server panel.
    func testF4IsAvailableForOneRegularFileInAnFTPPanel() async throws {
        _ = NSApplication.shared
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let panel = model.leftPanel
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        let location = try RemoteLocation(scheme: .ftp, host: "fixture.example.test")
        panel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location, session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 4, modified: nil)]
        )
        defer { panel.detachRemote() }
        model.activate(.left)
        panel.selection = [try XCTUnwrap(panel.entries.first?.id)]

        XCTAssertNil(model.editUnavailableReason(in: panel))
        XCTAssertTrue(model.canPerformFileCommand(.edit))
    }

    /// A link (uploading would replace it with a file), a folder and several items are refused
    /// from the listing alone; SMB keeps today's reason.
    func testF4RefusesALinkAFolderAndSeveralItemsOnAServerAndKeepsSMB() async throws {
        let model = try isolatedModel()
        let panel = model.leftPanel
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        let location = try RemoteLocation(scheme: .sftp, host: "fixture.example.test")
        panel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location, session: RemoteSession(location: location),
            initialEntries: [
                RemoteEntry(name: "alias.txt", isDirectory: false, size: nil, modified: nil, isSymbolicLink: true),
                RemoteEntry(name: "folder", isDirectory: true, size: nil, modified: nil),
                RemoteEntry(name: "note.txt", isDirectory: false, size: 4, modified: nil),
            ]
        )
        model.activate(.left)
        try select("alias.txt", in: panel)
        XCTAssertFalse(model.canPerformFileCommand(.edit))
        XCTAssertEqual(model.fileCommandDisabledReason(.edit), L10n.string("edit.disabled.remoteLink"))
        // Even when asked directly, nothing is downloaded and the user is told why.
        model.editRemoteFile(try XCTUnwrap(panel.selectedEntries.first))
        XCTAssertEqual(model.errorMessage, L10n.string("edit.remote.link", "alias.txt"))
        XCTAssertTrue(model.remoteEdits.isEmpty)
        model.presentError(nil)

        try select("folder", in: panel)
        XCTAssertEqual(model.editUnavailableReason(in: panel), L10n.string("edit.disabled.remoteSelection"))
        panel.selection = Set(panel.entries.map(\.id))
        XCTAssertEqual(model.editUnavailableReason(in: panel), L10n.string("edit.disabled.remoteSelection"))
        panel.detachRemote()
        try await awaitState(of: panel, description: "local again") { !panel.isLoading }

        let share = try temporaryDirectory()
        try Data("x".utf8).write(to: share.appendingPathComponent("smb.txt"))
        panel.attachSMBReadOnly(at: share, label: "SMB", location: try RemoteLocation(scheme: .smb, host: "nas.example.test"))
        try await awaitState(of: panel, description: "SMB listing") { !panel.isLoading }
        panel.selection = Set(panel.entries.map(\.id))
        XCTAssertEqual(model.editUnavailableReason(in: panel), L10n.string("edit.disabled.remote"))
        XCTAssertTrue(model.remoteEdits.isEmpty)
    }

    /// The whole flow on both protocols: private copy, editor chosen as local F4 does, saves in
    /// place and by replacing the file, no upload before the user confirms, then an upload through
    /// a temporary name that keeps the SFTP permissions and the copy's modification time.
    func testF4EditsAServerFileThroughAPrivateCopyAndUploadsOnlyAfterConfirmation() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let remoteFile = f.remote.appendingPathComponent("note.txt")
            let original = Data("original \(kind)\n".utf8)
            try original.write(to: remoteFile)
            XCTAssertEqual(chmod(remoteFile.path, 0o664), 0)
            let model = try await attachedModel(f)
            var opened: [(URL, URL)] = []
            model.editorOpener = { file, application, _ in opened.append((file, application)) }
            var prompts: [NSAlert] = []
            let previousPrompt = AppModel.runPrompt
            AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
            defer { AppModel.runPrompt = previousPrompt }

            try select("note.txt", in: model.leftPanel)
            XCTAssertTrue(model.canPerformFileCommand(.edit), kind)
            model.performFileCommand(.edit)
            let session = try XCTUnwrap(model.remoteEdits.first, kind)
            try await awaitState(of: session, description: "\(kind) download") { session.phase == .editing }
            XCTAssertNil(model.errorMessage, kind)
            let copy = try XCTUnwrap(session.localURL, kind)
            let root = model.remoteEditDirectory
            XCTAssertEqual(copy.lastPathComponent, "note.txt", kind)
            XCTAssertEqual(copy.deletingLastPathComponent().deletingLastPathComponent().path, root.path, kind)
            XCTAssertEqual(try permissions(root), 0o700, kind)
            XCTAssertEqual(try permissions(copy.deletingLastPathComponent()), 0o700, kind)
            XCTAssertEqual(try permissions(copy), 0o600, kind)
            XCTAssertEqual(try Data(contentsOf: copy), original, kind)
            XCTAssertEqual(opened.map(\.0), [copy], kind)
            XCTAssertEqual(opened.map(\.1.path), [fakeEditor], "\(kind): the configured editor, as local F4")
            let listed = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "note.txt" })
            XCTAssertEqual(session.serverPath, "127.0.0.1:" + listed.url.path, kind)

            // Saved in place, several times quickly: one pending question, nothing uploaded.
            for index in 0..<3 {
                let handle = try FileHandle(forWritingTo: copy)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data("in place \(index) \(kind)\n".utf8))
                try handle.close()
            }
            try await awaitState(of: session, description: "\(kind) in-place save") { session.phase == .changed }
            XCTAssertEqual(model.remoteEdits.count, 1, kind)
            XCTAssertTrue(prompts.isEmpty, "\(kind): the question is not a modal prompt")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(try Data(contentsOf: remoteFile), original, "\(kind): nothing is uploaded without confirmation")
            if let ftp = f.ftp { XCTAssertFalse(ftp.commands.contains("STOR"), kind) }

            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) upload", timeout: 15) { session.phase == .editing }
            XCTAssertTrue(prompts.isEmpty, "\(kind): an unchanged server file needs no confirmation")
            XCTAssertEqual(try Data(contentsOf: remoteFile), Data("in place 2 \(kind)\n".utf8), kind)
            XCTAssertEqual(try modificationSeconds(remoteFile), try modificationSeconds(copy), "\(kind): #215")
            if kind == "sftp" {
                XCTAssertEqual(try permissions(remoteFile), 0o664, "SFTP keeps the remote file's permissions")
            }
            XCTAssertEqual(try permissions(copy), 0o600, "\(kind): the copy stays private")
            XCTAssertEqual(try uploadLeftovers(in: f.remote), [], kind)
            if let ftp = f.ftp {
                XCTAssertTrue(ftp.commands.contains("STOR") && ftp.commands.contains("RNFR") && ftp.commands.contains("RNTO"), "\(ftp.commands)")
            }

            // Saved by writing a new file and renaming it over the copy, as many editors do.
            let staged = copy.deletingLastPathComponent().appendingPathComponent(".note.txt.sb-save")
            let replaced = Data("replaced \(kind)\n".utf8)
            try replaced.write(to: staged)
            XCTAssertEqual(rename(staged.path, copy.path), 0)
            try await awaitState(of: session, description: "\(kind) replacing save") { session.phase == .changed }
            XCTAssertEqual(try Data(contentsOf: remoteFile), Data("in place 2 \(kind)\n".utf8), kind)
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) second upload", timeout: 15) { session.phase == .editing }
            XCTAssertEqual(try Data(contentsOf: remoteFile), replaced, kind)
            if kind == "sftp" { XCTAssertEqual(try permissions(remoteFile), 0o664) }
            XCTAssertTrue(prompts.isEmpty, "\(kind): the last upload is the new base for the server check")

            // Saved by moving the old file aside first and putting the new one in its place a
            // little later: only the folder shows the second step.
            let backup = copy.deletingLastPathComponent().appendingPathComponent("note.txt~")
            XCTAssertEqual(rename(copy.path, backup.path), 0)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(session.phase, .editing, "\(kind): a missing copy is not a save")
            let third = Data("third \(kind)\n".utf8)
            try third.write(to: staged)
            XCTAssertEqual(rename(staged.path, copy.path), 0)
            try await awaitState(of: session, description: "\(kind) save with a backup") { session.phase == .changed }
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) third upload", timeout: 15) { session.phase == .editing }
            XCTAssertEqual(try Data(contentsOf: remoteFile), third, kind)
            try FileManager.default.removeItem(at: backup)

            // Done on an unchanged copy removes it and its folder.
            model.closeRemoteEdit(session)
            XCTAssertTrue(model.remoteEdits.isEmpty, kind)
            XCTAssertTrue(try editFolders(in: root).isEmpty, kind)
        }
    }

    private func rawName(_ name: String) -> String {
        name.utf8.map { String(format: "%%%02X", $0) }.joined()
    }

    func testF4RefusesCanonicalRenameOnFTP() async throws {
        let nfc = "\u{E9}.txt", nfd = "e\u{301}.txt"
        for (name, renamed) in [(nfc, nfd), (nfd, nfc)] {
            let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp as? FTPTestServer)
            let original = f.remote.appendingPathComponent(rawName(name))
            let other = f.remote.appendingPathComponent(rawName(renamed))
            try Data("original".utf8).write(to: original)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            let session = try await startEditing(name, in: model)
            let copy = try XCTUnwrap(session.localURL)
            try FileManager.default.moveItem(at: original, to: other)
            let afterRename = try FileManager.default.contentsOfDirectory(atPath: f.remote.path).sorted()
            try Data("my changes".utf8).write(to: copy)
            try await awaitState(of: session, description: "save") { session.phase == .changed }

            let previous = AppModel.runPrompt
            var prompts: [String] = []
            AppModel.runPrompt = { prompts.append($0.messageText); return .alertSecondButtonReturn }
            defer { AppModel.runPrompt = previous }
            let expected = L10n.string("edit.remote.unicodeRename", session.serverForm(of: "/" + renamed), copy.path)
            for attempt in 1...2 {
                let before = server.listingCommandCount
                model.uploadRemoteEdit(session)
                await session.task?.value
                XCTAssertEqual(session.phase, .failed(expected))
                XCTAssertEqual(prompts, Array(repeating: L10n.string("edit.remote.missingTitle", session.serverPath), count: attempt))
                XCTAssertEqual(server.listingCommandCount - before, 1)
                XCTAssertFalse(server.commands.contains { $0 == "STOR" || $0 == "RNTO" })
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.remote.path).sorted(), afterRename)
                XCTAssertEqual(try Data(contentsOf: other), Data("original".utf8))
                XCTAssertEqual(try Data(contentsOf: copy), Data("my changes".utf8))
                if case .failed(let message) = session.phase {
                    XCTAssertEqual(Data(message.utf8), Data(expected.utf8))
                }
            }
        }
    }

    func testF4RefusesCanonicalRenameOnSFTP() async throws {
        let model = try isolatedModel()
        let root = try temporaryDirectory()
        let name = "\u{E9}.txt", renamed = "e\u{301}.txt"
        let copy = root.appendingPathComponent(name)
        try Data("original".utf8).write(to: copy)
        let service = RenamedEditService(sibling: renamed)
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: 22, path: "/docs")
        let session = RemoteEditSession(name: name, remotePath: "/docs/" + name, location: location,
                                        service: service, file: RemoteViewerFile(root: root), total: nil)
        model.remoteEdits = [session]
        session.didDownload(to: copy, server: RemoteEntry(name: name, isDirectory: false, size: 8, modified: nil),
                            copy: try XCTUnwrap(RemoteEditCopyState.capture(at: copy)))
        try Data("my changes".utf8).write(to: copy)
        session.evaluateLocalCopy()
        let previous = AppModel.runPrompt
        AppModel.runPrompt = { _ in .alertSecondButtonReturn }
        defer { AppModel.runPrompt = previous }
        model.uploadRemoteEdit(session)
        await session.task?.value
        let expected = L10n.string("edit.remote.unicodeRename", session.serverForm(of: "/docs/" + renamed), copy.path)
        XCTAssertEqual(session.phase, .failed(expected))
        XCTAssertEqual(try Data(contentsOf: copy), Data("my changes".utf8))
    }

    func testF4ListsSiblingsOnlyForMissingUnicodeNames() async throws {
        for name in ["note.txt", "\u{E9}.txt"] {
            let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp as? FTPTestServer)
            let target = f.remote.appendingPathComponent(name == "note.txt" ? name : rawName(name))
            try Data("original".utf8).write(to: target)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            let session = try await startEditing(name, in: model)
            let copy = try XCTUnwrap(session.localURL)
            let previous = AppModel.runPrompt
            var prompts: [String] = []
            AppModel.runPrompt = { prompts.append($0.messageText); return .alertSecondButtonReturn }
            defer { AppModel.runPrompt = previous }

            for missing in [false, true] {
                if missing { try FileManager.default.removeItem(at: target) }
                let changes = Data((missing ? "recreated" : "saved").utf8)
                try changes.write(to: copy)
                try await awaitState(of: session, description: "save") { session.phase == .changed }
                let before = server.listingCommandCount
                model.uploadRemoteEdit(session)
                await session.task?.value
                XCTAssertEqual(session.phase, .editing)
                XCTAssertEqual(prompts, missing ? [L10n.string("edit.remote.missingTitle", session.serverPath)] : [])
                XCTAssertEqual(try Data(contentsOf: target), changes)
                // FTP already lists twice to check the staged upload and rename.
                let extra = missing && name != "note.txt" ? 1 : 0
                XCTAssertEqual(server.listingCommandCount - before, 2 + extra, name)
            }
        }
    }

    /// The upload looks at the server file again: a changed or missing file needs an explicit
    /// Overwrite with Cancel as the default (Return), a link in its place is never replaced.
    func testAServerFileChangedMissingOrReplacedIsNotOverwrittenWithoutAnExplicitChoice() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let remoteFile = f.remote.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: remoteFile)
        XCTAssertEqual(chmod(remoteFile.path, 0o640), 0)
        let model = try await attachedModel(f)
        model.editorOpener = { _, _, _ in }
        var prompts: [NSAlert] = []
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        let previousPrompt = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0); return answer }
        defer { AppModel.runPrompt = previousPrompt }
        let session = try await startEditing("note.txt", in: model)
        let copy = try XCTUnwrap(session.localURL)

        // Someone else changes the file on the server.
        let theirs = Data("their longer change".utf8)
        try theirs.write(to: remoteFile)
        try Data("mine".utf8).write(to: copy)
        try await awaitState(of: session, description: "save") { session.phase == .changed }
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "declined") { session.phase == .changed && prompts.count == 1 }
        let alert = try XCTUnwrap(prompts.last)
        XCTAssertEqual(alert.messageText, L10n.string("edit.remote.changedTitle", session.serverPath))
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.string("dialog.cancel"), L10n.string("edit.remote.overwrite")])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return cancels")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "", "Overwrite has no key")
        XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, "Cancel keeps the server file")
        XCTAssertEqual(try Data(contentsOf: copy), Data("mine".utf8))

        answer = .alertSecondButtonReturn
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "overwrite", timeout: 15) { session.phase == .editing }
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(try Data(contentsOf: remoteFile), Data("mine".utf8))
        XCTAssertEqual(try permissions(remoteFile), 0o640)

        // The file is gone on the server: uploading would create it again, so it asks too.
        try FileManager.default.removeItem(at: remoteFile)
        try Data("mine again".utf8).write(to: copy)
        try await awaitState(of: session, description: "save 2") { session.phase == .changed }
        answer = .alertFirstButtonReturn
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "missing declined") { session.phase == .changed && prompts.count == 3 }
        XCTAssertEqual(prompts.last?.messageText, L10n.string("edit.remote.missingTitle", session.serverPath))
        XCTAssertEqual(prompts.last?.buttons.first?.keyEquivalent, "\r")
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteFile.path), "Nothing is created after Cancel")

        // A link now has the file's name: it is refused, not replaced, and the copy stays.
        try Data("target".utf8).write(to: f.remote.appendingPathComponent("target.txt"))
        try FileManager.default.createSymbolicLink(atPath: remoteFile.path, withDestinationPath: "target.txt")
        answer = .alertSecondButtonReturn
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "link refused") {
            if case .failed = session.phase { return true }
            return false
        }
        XCTAssertEqual(session.phase, .failed(RemoteEditError.notReplaceable(session.serverPath, copy.path).localizedDescription))
        XCTAssertEqual(prompts.count, 3, "A link is refused without asking")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: remoteFile.path), "target.txt")
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("target.txt")), Data("target".utf8))
        XCTAssertEqual(try Data(contentsOf: copy), Data("mine again".utf8))
        XCTAssertEqual(try uploadLeftovers(in: f.remote), [])
    }

    /// #236: the server file changes (size and time, or time alone) while the edited copy is
    /// written under its temporary name. The rename must not replace it: the copy stays, the
    /// message names the server file and any temporary file left on the server, and Upload Again
    /// asks the existing "changed on the server" question. An unchanged file is replaced as before.
    func testAServerFileChangedDuringTheUploadIsNotReplaced() async throws {
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            for sizeChanges in [true, false] {
                let label = "\(kind) \(sizeChanges ? "size and time" : "time only")"
                let f = try await fixture(kind); defer { f.stop() }
                let remoteFile = f.remote.appendingPathComponent("note.txt")
                try Data("original".utf8).write(to: remoteFile)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                      ofItemAtPath: remoteFile.path)
                let model = try await attachedModel(f)
                model.editorOpener = { _, _, _ in }
                var prompts: [NSAlert] = []
                var answer = NSApplication.ModalResponse.alertFirstButtonReturn
                let previousPrompt = AppModel.runPrompt
                AppModel.runPrompt = { prompts.append($0); return answer }
                defer { AppModel.runPrompt = previousPrompt }
                let started = try await startEditing("note.txt", in: model)
                let copy = try XCTUnwrap(started.localURL, label)

                // The same edit, through a service that lets another writer change the server file
                // once, right after the copy was written under its temporary name.
                let theirs = Data((sizeChanges ? "their longer change" : "THEIRS!!").utf8)
                let hook = EditChangeOnce {
                    try? theirs.write(to: remoteFile)
                    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                                           ofItemAtPath: remoteFile.path)
                }
                let session = RemoteEditSession(name: started.name, remotePath: started.remotePath, location: started.location,
                                                service: EditHookedService(inner: started.service, afterWrite: hook.fire),
                                                file: started.file, total: nil)
                session.didDownload(to: copy, server: try XCTUnwrap(started.baseline, label), copy: try XCTUnwrap(started.verified, label))
                started.stopWatching()
                model.remoteEdits = [session]

                try Data("mine".utf8).write(to: copy)
                session.evaluateLocalCopy()
                XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, label)
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(label) upload", timeout: 15) {
                    if case .failed = session.phase { return true }
                    return session.phase == RemoteEditSession.Phase.editing
                }
                XCTAssertTrue(hook.fired, label)
                XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, "\(label): the changed server file must stay")
                XCTAssertEqual(try Data(contentsOf: copy), Data("mine".utf8), "\(label): the edited copy must stay")
                guard case .failed(let message) = session.phase else { XCTFail("\(label): \(session.phase)"); continue }
                XCTAssertTrue(message.contains(session.serverPath), "\(label): \(message)")
                for leftover in try uploadLeftovers(in: f.remote) {
                    XCTAssertTrue(message.contains(leftover), "\(label): the message must name \(leftover): \(message)")
                }
                // Found right before the rename: exactly one staged copy stays and is named.
                let leftovers = try uploadLeftovers(in: f.remote)
                XCTAssertEqual(leftovers.count, 1, label)
                if let leftover = leftovers.first {
                    let staged = session.serverForm(of: RemotePath.child(RemotePath.parent(session.remotePath), leftover))
                    XCTAssertEqual(message, L10n.string("edit.remote.changedBeforeReplace", session.serverPath, staged), label)
                }
                XCTAssertTrue(prompts.isEmpty, label)
                XCTAssertTrue(session.canUpload, label)

                // Upload Again asks the existing question; Cancel keeps their file.
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(label) declined") { session.phase == RemoteEditSession.Phase.changed && prompts.count == 1 }
                XCTAssertEqual(prompts.last?.messageText, L10n.string("edit.remote.changedTitle", session.serverPath), label)
                XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, label)

                // Overwrite: the server file is unchanged since that question and is replaced.
                answer = .alertSecondButtonReturn
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(label) overwrite", timeout: 15) { session.phase == RemoteEditSession.Phase.editing }
                XCTAssertEqual(prompts.count, 2, label)
                XCTAssertEqual(try Data(contentsOf: remoteFile), Data("mine".utf8), label)
                session.stopWatching()
            }
        }
    }

    /// #250: on FTP and FTPS the server file changes (size and time, or time alone) after the
    /// engine's last check, just before the rename. The listing the rename reads before RNTO shows
    /// it: no RNTO is sent, their file and the staged copy both stay, the message names the staged
    /// copy and Upload Again asks the existing "changed on the server" question.
    func testAServerFileChangedJustBeforeTheFTPRenameIsNotReplaced() async throws {
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            for sizeChanges in [true, false] {
                let label = "\(kind) \(sizeChanges ? "size and time" : "time only")"
                let f = try await fixture(kind); defer { f.stop() }
                let ftp = try XCTUnwrap(f.ftp, label)
                let remoteFile = f.remote.appendingPathComponent("note.txt")
                try Data("original".utf8).write(to: remoteFile)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                      ofItemAtPath: remoteFile.path)
                let model = try await attachedModel(f)
                model.editorOpener = { _, _, _ in }
                var prompts: [NSAlert] = []
                let previousPrompt = AppModel.runPrompt
                AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
                defer { AppModel.runPrompt = previousPrompt }
                let started = try await startEditing("note.txt", in: model)
                let copy = try XCTUnwrap(started.localURL, label)

                // Another writer changes the server file once, after the engine's own lookup of
                // the target and before the rename reaches the FTP backend.
                let theirs = Data((sizeChanges ? "their longer change" : "THEIRS!!").utf8)
                let hook = EditChangeOnce {
                    try? theirs.write(to: remoteFile)
                    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                                           ofItemAtPath: remoteFile.path)
                }
                let session = RemoteEditSession(name: started.name, remotePath: started.remotePath, location: started.location,
                                                service: EditHookedService(inner: started.service, afterWrite: {}, beforeRename: hook.fire),
                                                file: started.file, total: nil)
                session.didDownload(to: copy, server: try XCTUnwrap(started.baseline, label), copy: try XCTUnwrap(started.verified, label))
                started.stopWatching()
                model.remoteEdits = [session]

                let mine = Data("mine".utf8)
                try mine.write(to: copy)
                session.evaluateLocalCopy()
                XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, label)
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(label) upload", timeout: 15) {
                    if case .failed = session.phase { return true }
                    return session.phase == RemoteEditSession.Phase.editing
                }
                XCTAssertTrue(hook.fired, label)
                XCTAssertTrue(ftp.commands.contains("STOR"), "\(label): \(ftp.commands)")
                XCTAssertFalse(ftp.commands.contains("RNTO"), "\(label): no replacing RNTO may be sent: \(ftp.commands)")
                XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, "\(label): the changed server file must stay")
                XCTAssertEqual(try Data(contentsOf: copy), mine, "\(label): the edited copy must stay")
                let leftovers = try uploadLeftovers(in: f.remote)
                XCTAssertEqual(leftovers.count, 1, label)
                let leftover = try XCTUnwrap(leftovers.first, label)
                XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(leftover)), mine,
                               "\(label): the staged copy holds the edit")
                guard case .failed(let message) = session.phase else { XCTFail("\(label): \(session.phase)"); continue }
                let staged = session.serverForm(of: RemotePath.child(RemotePath.parent(session.remotePath), leftover))
                XCTAssertEqual(message, L10n.string("edit.remote.changedBeforeReplace", session.serverPath, staged), label)
                XCTAssertTrue(prompts.isEmpty, label)
                XCTAssertTrue(session.canUpload, label)

                // Upload Again asks the existing question; Cancel keeps their file.
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(label) declined") {
                    session.phase == RemoteEditSession.Phase.changed && prompts.count == 1
                }
                XCTAssertEqual(prompts.last?.messageText, L10n.string("edit.remote.changedTitle", session.serverPath), label)
                XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, label)
                XCTAssertFalse(ftp.commands.contains("RNTO"), label)
                session.stopWatching()
            }
        }
    }

    /// #251: another client writes the server file right after the upload's rename, before the
    /// edit looks it up again. That file is not the uploaded copy, so it must not become the base:
    /// the next save asks the existing "changed on the server" question and Cancel keeps it.
    func testAServerFileWrittenRightAfterTheUploadIsNotReplacedWithoutAsking() async throws {
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let remoteFile = f.remote.appendingPathComponent("note.txt")
            try Data("original".utf8).write(to: remoteFile)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            var prompts: [NSAlert] = []
            let previousPrompt = AppModel.runPrompt
            AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
            defer { AppModel.runPrompt = previousPrompt }
            let started = try await startEditing("note.txt", in: model)
            let copy = try XCTUnwrap(started.localURL, kind)

            let theirs = Data("their longer change".utf8)
            let hook = EditChangeOnce { try? theirs.write(to: remoteFile) }
            let session = RemoteEditSession(name: started.name, remotePath: started.remotePath, location: started.location,
                                            service: EditHookedService(inner: started.service, afterWrite: {}, afterRename: hook.fire),
                                            file: started.file, total: nil)
            session.didDownload(to: copy, server: try XCTUnwrap(started.baseline, kind), copy: try XCTUnwrap(started.verified, kind))
            started.stopWatching()
            model.remoteEdits = [session]

            try Data("mine".utf8).write(to: copy)
            session.evaluateLocalCopy()
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) upload", timeout: 15) {
                if case .failed = session.phase { return true }
                return session.phase == RemoteEditSession.Phase.editing
            }
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.editing, kind)
            XCTAssertTrue(hook.fired, kind)
            XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, kind)
            XCTAssertTrue(prompts.isEmpty, kind)

            // The next save asks; Cancel keeps their file and the edit.
            let mine = Data("mine again".utf8)
            try mine.write(to: copy)
            session.evaluateLocalCopy()
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) second upload", timeout: 15) {
                if case .failed = session.phase { return true }
                return session.phase == RemoteEditSession.Phase.editing || (session.phase == .changed && !prompts.isEmpty)
            }
            XCTAssertEqual(prompts.map(\.messageText), [L10n.string("edit.remote.changedTitle", session.serverPath)],
                           "\(kind): the file written after the upload must not be replaced without asking")
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, "\(kind): Cancel keeps their file")
            XCTAssertEqual(try Data(contentsOf: copy), mine, kind)
            session.stopWatching()
        }
    }

    /// #258: on FTP and FTPS with MFMT, another client stores content of the uploaded copy's
    /// length after the server confirmed the copy's time and before the edit looks the file up
    /// again. Its clearly different time shows it is not the uploaded copy: the next save asks the
    /// existing "changed on the server" question and Cancel keeps both contents.
    func testASameSizeServerFileWrittenAfterTheTimeWasSetIsNotReplacedWithoutAsking() async throws {
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let ftp = try XCTUnwrap(f.ftp, kind)
            let remoteFile = f.remote.appendingPathComponent("note.txt")
            try Data("original".utf8).write(to: remoteFile)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            var prompts: [NSAlert] = []
            let previousPrompt = AppModel.runPrompt
            AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
            defer { AppModel.runPrompt = previousPrompt }
            let started = try await startEditing("note.txt", in: model)
            let copy = try XCTUnwrap(started.localURL, kind)

            let mine = Data("mine".utf8), theirs = Data("else".utf8)
            let hook = EditChangeOnce {
                try? theirs.write(to: remoteFile)
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                       ofItemAtPath: remoteFile.path)
            }
            let session = RemoteEditSession(name: started.name, remotePath: started.remotePath, location: started.location,
                                            service: EditHookedService(inner: started.service, afterWrite: {}, afterTime: hook.fire),
                                            file: started.file, total: nil)
            session.didDownload(to: copy, server: try XCTUnwrap(started.baseline, kind), copy: try XCTUnwrap(started.verified, kind))
            started.stopWatching()
            model.remoteEdits = [session]

            try mine.write(to: copy)
            session.evaluateLocalCopy()
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) upload", timeout: 15) {
                if case .failed = session.phase { return true }
                return session.phase == RemoteEditSession.Phase.editing
            }
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.editing, kind)
            XCTAssertTrue(ftp.commands.contains("MFMT"), "\(kind): \(ftp.commands)")
            XCTAssertTrue(hook.fired, kind)
            XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, kind)
            XCTAssertTrue(prompts.isEmpty, kind)

            // The next save asks; Cancel keeps their file and the edit.
            let again = Data("mine again".utf8)
            try again.write(to: copy)
            session.evaluateLocalCopy()
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            model.uploadRemoteEdit(session)
            try await awaitState(of: session, description: "\(kind) second upload", timeout: 15) {
                if case .failed = session.phase { return true }
                return session.phase == RemoteEditSession.Phase.editing || (session.phase == .changed && !prompts.isEmpty)
            }
            XCTAssertEqual(prompts.map(\.messageText), [L10n.string("edit.remote.changedTitle", session.serverPath)],
                           "\(kind): the same-size file written after MFMT must not be replaced without asking")
            XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
            XCTAssertEqual(try Data(contentsOf: remoteFile), theirs, "\(kind): Cancel keeps their file")
            XCTAssertEqual(try Data(contentsOf: copy), again, kind)
            session.stopWatching()
        }
    }

    /// #262: pin a limitation. Without modify, a same-size replacement goes unnoticed.
    func testWithoutModifyFactTheNextSaveOverwritesASameSizeChangeWithoutAsking() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind, noModifyFact: true); defer { f.stop() }
            let ftp = try XCTUnwrap(f.ftp)
            let file = f.remote.appendingPathComponent("note.txt")
            try Data("original".utf8).write(to: file)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            let previous = AppModel.runPrompt
            defer { AppModel.runPrompt = previous }
            AppModel.runPrompt = { alert in
                XCTFail("\(kind): \(alert.messageText)")
                return .alertFirstButtonReturn
            }
            let session = try await startEditing("note.txt", in: model)
            defer { session.stopWatching() }
            for content in ["first", "second"] {
                try await saveAndCheck(content, session: session, model: model, file: file, kind: kind)
                XCTAssertNil(try XCTUnwrap(session.baseline).modified, kind)
            }

            try Data("theirs".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                 ofItemAtPath: file.path)
            XCTAssertEqual(try Data(contentsOf: file), Data("theirs".utf8))
            try await saveAndCheck("third save", session: session, model: model, file: file, kind: kind)
            XCTAssertTrue(ftp.commands.contains("MLST"), kind)
            XCTAssertTrue(ftp.commands.contains("MLSD"), kind)
            XCTAssertEqual(ftp.commands.filter { $0 == "MFMT" }.count, 3, kind)
        }
    }

    /// #262: contrary to "one extra question", each Overwrite leaves the next baseline unverified.
    func testPersistentTimeOffsetAfterMFMTAsksOnEverySubsequentUpload() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind, modifyOffset: 3600); defer { f.stop() }
            let ftp = try XCTUnwrap(f.ftp)
            let file = f.remote.appendingPathComponent("note.txt")
            try Data("original".utf8).write(to: file)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            var prompts: [String] = []
            let previous = AppModel.runPrompt
            defer { AppModel.runPrompt = previous }
            AppModel.runPrompt = { prompts.append($0.messageText); return .alertSecondButtonReturn }
            let session = try await startEditing("note.txt", in: model)
            defer { session.stopWatching() }
            for (index, content) in ["first", "second", "third save"].enumerated() {
                prompts.removeAll()
                try await saveAndCheck(content, session: session, model: model, file: file, kind: kind)
                XCTAssertEqual(prompts, index == 0 ? [] : [L10n.string("edit.remote.changedTitle", session.serverPath)], kind)
                XCTAssertEqual(ftp.commands.filter { $0 == "MFMT" }.count, index + 1, kind)
                let actual = try XCTUnwrap(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                XCTAssertEqual(Int(actual.timeIntervalSince1970), try XCTUnwrap(session.verified).modifiedSeconds, kind)
                let reported = try XCTUnwrap(session.baseline?.modified)
                XCTAssertEqual(reported.timeIntervalSince(actual), 3600, accuracy: 1, kind)
            }
            XCTAssertTrue(ftp.commands.contains("MLST"), kind)
        }
    }

    private func saveAndCheck(_ content: String, session: RemoteEditSession, model: AppModel, file: URL, kind: String) async throws {
        let data = Data(content.utf8)
        try data.write(to: XCTUnwrap(session.localURL))
        session.evaluateLocalCopy()
        XCTAssertEqual(session.phase, .changed, kind)
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "\(kind) \(content)", timeout: 15) {
            if case .failed = session.phase { return true }
            return session.phase == .editing || session.phase == .changed
        }
        XCTAssertEqual(session.phase, .editing, kind)
        XCTAssertEqual(try Data(contentsOf: file), data, kind)
    }

    /// #251: ordinary saves, one after another, upload without any question.
    func testConsecutiveSavesUploadWithoutAsking() async throws {
        try await checkConsecutiveSaves(name: "note.txt")
    }

    func testF4SavesTheSpacedNameOnly() async throws {
        try await checkConsecutiveSaves(name: "note.txt ")
    }

    func testConsecutiveSavesWithoutConfirmedFTPTimeUploadWithoutAsking() async throws {
        try await checkConsecutiveSaves(name: "note.txt", kinds: ["ftp", "ftps"], noMFMT: true)
        try await checkConsecutiveSaves(name: "note.txt", kinds: ["ftp", "ftps"], mfmtFails: true)
    }

    func testExactRemoteEditNames() async throws {
        for name in ["caf\u{e9}", "cafe\u{301}"] {
            try await checkConsecutiveSaves(name: name, kinds: ["ftp", "sftp"] + ProFTPDTestServer.kinds)
        }
    }

    private func checkConsecutiveSaves(name: String, kinds: [String] = ["ftp", "ftps", "sftp"] + ProFTPDTestServer.kinds,
                                       noMFMT: Bool = false, mfmtFails: Bool = false) async throws {
        for kind in kinds {
            let f = try await fixture(kind, noMFMT: noMFMT, mfmtFails: mfmtFails); defer { f.stop() }
            let remoteFile = f.remote.appendingPathComponent(name)
            let sibling = f.remote.appendingPathComponent("note.txt")
            let untouched = Data("untouched".utf8)
            if sibling != remoteFile { try untouched.write(to: sibling) }
            // Foundation file writes can decompose the name before APFS sees it.
            let seed = f.remote.appendingPathComponent("edit-seed")
            try Data("original".utf8).write(to: seed)
            XCTAssertEqual(Darwin.rename(seed.path, RemotePath.child(f.remote.path, name)), 0)
            let model = try await attachedModel(f)
            model.editorOpener = { _, _, _ in }
            var prompts: [NSAlert] = []
            let previousPrompt = AppModel.runPrompt
            AppModel.runPrompt = { prompts.append($0); return .alertFirstButtonReturn }
            defer { AppModel.runPrompt = previousPrompt }
            let session = try await startEditing(name, in: model)
            XCTAssertEqual(Data(session.name.utf8), Data(name.utf8), kind)
            let copy = try XCTUnwrap(session.localURL, kind)
            for content in ["first save", "the second, longer save"] {
                try Data(content.utf8).write(to: copy)
                if noMFMT || mfmtFails {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: copy.path)
                }
                session.evaluateLocalCopy()
                XCTAssertEqual(session.phase, RemoteEditSession.Phase.changed, kind)
                model.uploadRemoteEdit(session)
                try await awaitState(of: session, description: "\(kind) \(content)", timeout: 15) {
                    if case .failed = session.phase { return true }
                    return session.phase == RemoteEditSession.Phase.editing || !prompts.isEmpty
                }
                XCTAssertTrue(prompts.isEmpty, "\(kind) \(content): \(prompts.map(\.messageText))")
                XCTAssertEqual(session.phase, RemoteEditSession.Phase.editing, "\(kind) \(content)")
                if sibling != remoteFile {
                    XCTAssertEqual(try Data(contentsOf: sibling), untouched, kind)
                    if let ftp = f.ftp {
                        let path = RemotePath.child(try XCTUnwrap(f.ftpSession).location.path, name)
                        XCTAssertTrue(ftp.pathCommands.contains { $0.utf8.elementsEqual(("RNTO " + path).utf8) }, "\(kind) \(ftp.pathCommands)")
                    }
                }
                XCTAssertEqual(try Data(contentsOf: remoteFile), Data(content.utf8), "\(kind) \(content)")
            }
        }
    }

    /// A lost connection keeps the copy, says where it is and can show it in Finder; the
    /// edit can be discarded only after the user confirms.
    func testAFailedUploadKeepsTheCopyAndShowsWhereItIs() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let remoteFile = f.remote.appendingPathComponent("note.txt")
        try Data("original".utf8).write(to: remoteFile)
        let model = try await attachedModel(f)
        model.editorOpener = { _, _, _ in }
        var revealed: [URL] = []
        model.fileRevealer = { revealed.append($0) }
        var prompts: [NSAlert] = []
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        let previousPrompt = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0); return answer }
        defer { AppModel.runPrompt = previousPrompt }
        let session = try await startEditing("note.txt", in: model)
        let copy = try XCTUnwrap(session.localURL)
        try Data("edited".utf8).write(to: copy)
        try await awaitState(of: session, description: "save") { session.phase == .changed }

        // The tab is disconnected: the session's service is gone.
        model.disconnectRemote(from: .left)
        model.uploadRemoteEdit(session)
        try await awaitState(of: session, description: "failure", timeout: 15) {
            if case .failed = session.phase { return true }
            return false
        }
        XCTAssertEqual(try Data(contentsOf: copy), Data("edited".utf8), "The edit is kept")
        XCTAssertEqual(try Data(contentsOf: remoteFile), Data("original".utf8))
        XCTAssertTrue(session.canUpload)
        model.revealRemoteEditCopy(session)
        XCTAssertEqual(revealed, [copy])

        // Closing a changed copy asks; Cancel (the default) keeps everything.
        model.closeRemoteEdit(session)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts.last?.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(model.remoteEdits.count, 1)
        XCTAssertEqual(try Data(contentsOf: copy), Data("edited".utf8))
        answer = .alertSecondButtonReturn
        model.closeRemoteEdit(session)
        XCTAssertTrue(model.remoteEdits.isEmpty)
        XCTAssertTrue(try editFolders(in: model.remoteEditDirectory).isEmpty, "Discarded after the user chose it")
    }

    /// Quitting with edits that were not uploaded asks first and keeps those copies; an unchanged
    /// copy is removed, but never a file that took its place.
    func testQuittingAsksForUnuploadedEditsKeepsThemAndRemovesOnlyUnchangedCopies() async throws {
        let backend = EditFTPBackend(payload: Data("downloaded".utf8))
        let model = try await fakeModel(backend: backend, entries: ["a.txt", "b.txt", "c.txt"])
        model.editorOpener = { _, _, _ in }
        var sessions: [String: RemoteEditSession] = [:]
        for name in ["a.txt", "b.txt", "c.txt"] { sessions[name] = try await startEditing(name, in: model) }
        let changed = try XCTUnwrap(sessions["a.txt"]?.localURL)
        let unchanged = try XCTUnwrap(sessions["b.txt"]?.localURL)
        let substituted = try XCTUnwrap(sessions["c.txt"]?.localURL)
        let delegate = AppQuitDelegate()
        delegate.model = model
        var asked = 0
        var answer = QuitAnswer.keepWorking
        delegate.ask = { asked += 1; return answer }
        delegate.hasModalWindow = { false }

        XCTAssertEqual(delegate.shouldTerminate(), .terminateNow, "Nothing to lose: no question")
        XCTAssertEqual(asked, 0)

        // Saved, and the watcher has not even reported it yet: the disk decides.
        try Data("my edit".utf8).write(to: changed)
        XCTAssertEqual(model.unuploadedRemoteEditCopies, [changed.path])
        XCTAssertEqual(delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(asked, 1)
        let alert = AppQuitDelegate.makeAlert(keptCopies: [changed.path], operationsRunning: false)
        XCTAssertEqual(alert.messageText, L10n.string("quit.remoteEdits.title"))
        XCTAssertTrue(alert.informativeText.contains(changed.path))
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return keeps working")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")

        // Another file took the place of the unchanged copy c.txt: it is not the app's to delete.
        try FileManager.default.removeItem(at: substituted)
        try Data("downloaded".utf8).write(to: substituted)
        XCTAssertEqual(model.unuploadedRemoteEditCopies.count, 2)

        answer = .quit(mainQueueRuns: true)
        XCTAssertEqual(delegate.shouldTerminate(), .terminateNow)
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(try Data(contentsOf: changed), Data("my edit".utf8), "A changed copy stays")
        XCTAssertEqual(try Data(contentsOf: substituted), Data("downloaded".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unchanged.path), "An unchanged copy is removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unchanged.deletingLastPathComponent().path))
        XCTAssertEqual(backend.uploads, 0, "Quitting uploads nothing")
    }

    /// Above the limit the user decides first; cancelling the download leaves no file and the
    /// connection keeps working.
    func testLargeFileAsksAndACancelledDownloadLeavesNothing() async throws {
        let backend = EditFTPBackend(payload: Data("small".utf8))
        let model = try await fakeModel(backend: backend, entries: ["large.bin"], size: AppModel.remoteViewerSizeLimit + 1)
        model.editorOpener = { _, _, _ in }
        var prompts: [NSAlert] = []
        let previousPrompt = AppModel.runPrompt
        AppModel.runPrompt = { prompts.append($0); return .alertSecondButtonReturn }
        defer { AppModel.runPrompt = previousPrompt }
        try select("large.bin", in: model.leftPanel)
        model.performFileCommand(.edit)
        XCTAssertEqual(prompts.map(\.messageText), [L10n.string("edit.remote.largeTitle", "large.bin")])
        XCTAssertTrue(model.remoteEdits.isEmpty)
        XCTAssertEqual(backend.downloads, 0)

        // The slow FTP fixture keeps the download running while the edit is closed (#197).
        let f = try await fixture("ftp", slow: true); defer { f.stop() }
        try Data(repeating: 0x41, count: 8 * 1024 * 1024).write(to: f.remote.appendingPathComponent("big.bin"))
        try Data("next".utf8).write(to: f.remote.appendingPathComponent("next.txt"))
        let ftpModel = try await attachedModel(f)
        ftpModel.editorOpener = { _, _, _ in }
        try select("big.bin", in: ftpModel.leftPanel)
        ftpModel.performFileCommand(.edit)
        let session = try XCTUnwrap(ftpModel.remoteEdits.first)
        try await awaitState(of: session, description: "download progress", timeout: 10) {
            if case .downloading(let received, let total) = session.phase { return received > 0 && total == 8 * 1024 * 1024 }
            return false
        }
        XCTAssertTrue(try editFolders(in: ftpModel.remoteEditDirectory).count == 1)
        ftpModel.closeRemoteEdit(session)
        XCTAssertTrue(ftpModel.remoteEdits.isEmpty)
        try await awaitFileSystem("no copy is left") { try self.editFolders(in: ftpModel.remoteEditDirectory).isEmpty }
        XCTAssertNil(ftpModel.errorMessage)

        let next = try await startEditing("next.txt", in: ftpModel)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(next.localURL)), Data("next".utf8), "The connection still works")
    }

    // MARK: - Fixtures

    private struct Fixture {
        let remote: URL
        let ftp: (any FTPCommandRecorder)?
        let sftp: SFTPTestServer?
        let ftpService: FTPConnectionService?
        let ftpSession: RemoteSession?
        let sftpService: SFTPConnectionService?
        func stop() { ftp?.stopServer(); sftp?.stop() }
    }

    private func fixture(_ kind: String, slow: Bool = false, noMFMT: Bool = false, mfmtFails: Bool = false,
                         noModifyFact: Bool = false, modifyOffset: Int = 0, rawPercentNames: Bool = false) async throws -> Fixture {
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
        if ProFTPDTestServer.kinds.contains(kind) {
            let server = try ProFTPDTestServer()
            let transfer = try await server.connect(kind)
            return Fixture(remote: server.remote, ftp: server, sftp: nil, ftpService: transfer.service,
                           ftpSession: transfer.session, sftpService: nil)
        }
        let server = try FTPTestServer(payload: Data("seed".utf8), slow: slow, rawPercentNames: rawPercentNames,
                                       noMFMT: noMFMT, mfmtFails: mfmtFails, noModifyFact: noModifyFact,
                                       modifyOffset: modifyOffset, deadline: 20)
        try server.start()
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let location = try RemoteLocation(scheme: kind == "ftps" ? .ftps : .ftp, host: "127.0.0.1", port: server.port)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        return Fixture(remote: server.remote, ftp: server, sftp: nil, ftpService: service, ftpSession: session, sftpService: nil)
    }

    private func isolatedModel() throws -> AppModel {
        _ = NSApplication.shared
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(fakeEditor, forKey: "editorApplicationPath")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-RemoteEditTests-\(UUID().uuidString)")
        let model = AppModel(userDefaults: defaults)
        addTeardownBlock { @MainActor in
            for session in model.remoteEdits { session.stopWatching(); session.task?.cancel() }
            try? FileManager.default.removeItem(at: root)
        }
        model.remoteEditDirectory = root
        model.fileRevealer = { _ in XCTFail("Finder must not be used") }
        model.editorOpener = { _, _, _ in XCTFail("No editor may be opened") }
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

    private func fakeModel(backend: EditFTPBackend, entries: [String], size: Int64 = 10) async throws -> AppModel {
        let model = try isolatedModel()
        let panel = model.leftPanel
        try await awaitState(of: panel, description: "local load") { !panel.isLoading }
        let location = try RemoteLocation(scheme: .ftp, host: "edit.example.test")
        backend.entries = entries.map { RemoteEntry(name: $0, isDirectory: false, size: size, modified: nil, isRegularFile: true) }
        panel.attachFTPReadOnly(service: FTPConnectionService(backend: backend), location: location,
                                session: RemoteSession(location: location), initialEntries: RemoteListing(entries: backend.entries))
        model.activate(.left)
        return model
    }

    private func startEditing(_ name: String, in model: AppModel) async throws -> RemoteEditSession {
        try select(name, in: model.active)
        model.performFileCommand(.edit)
        let session = try XCTUnwrap(model.remoteEdits.last, name)
        try await awaitState(of: session, description: "\(name) download", timeout: 10) { session.phase == .editing }
        return session
    }

    private func select(_ name: String, in panel: PanelModel) throws {
        let entry = try XCTUnwrap(panel.entries.first { $0.name == name }, name)
        panel.selection = [entry.id]
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-RemoteEditTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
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

    private func editFolders(in root: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
    }

    private func uploadLeftovers(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".RangeCommander-upload-") }
    }

    private func permissions(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mode & 0o7777
    }

    private func modificationSeconds(_ url: URL) throws -> Int {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mtimespec.tv_sec
    }
}

/// Writes its payload for every download and counts transfers; never touches a server.
private final class EditFTPBackend: FTPTransportBackend, @unchecked Sendable {
    private let payload: Data
    private let lock = NSLock()
    private var downloadCount = 0
    private var uploadCount = 0
    var downloads: Int { lock.withLock { downloadCount } }
    var uploads: Int { lock.withLock { uploadCount } }

    /// What the server folder lists, so that the lookup before a download finds the file.
    var entries: [RemoteEntry] = []

    init(payload: Data) { self.payload = payload }

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }
    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { entries }
    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Date {
        lock.withLock { uploadCount += 1 }
        throw FTPConnectionError.unsupportedMutation
    }
    var quarantine: FileQuarantineSource { .test }
    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult {
        lock.withLock { downloadCount += 1 }
        try payload.write(to: localURL, options: .withoutOverwriting)
        return TransferResult(destination: localURL, byteCount: Int64(payload.count))
    }
    func disconnect(_ session: RemoteSession) async {}
}

/// Runs its action after the first completed write only.
private final class EditChangeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let action: @Sendable () -> Void
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }
    var fired: Bool { lock.withLock { done } }
    @Sendable func fire() {
        let first = lock.withLock { () -> Bool in defer { done = true }; return !done }
        if first { action() }
    }
}

/// The edit's service with a hook after each upload write, before the engine renames the
/// temporary file over the target (#236).
private struct EditHookedService: RemoteTransferService {
    let inner: any RemoteTransferService
    let afterWrite: @Sendable () -> Void
    /// Runs before the rename is passed on, after the engine's own check of the target (#250).
    var beforeRename: @Sendable () -> Void = {}
    /// Runs after the rename returned, before the edit looks the server file up again (#251).
    var afterRename: @Sendable () -> Void = {}
    /// Runs after the modification time was set on the final name (FTP MFMT), before the edit
    /// looks the server file up again (#258).
    var afterTime: @Sendable () -> Void = {}
    func list(_ path: String) async throws -> [RemoteEntry] { try await inner.list(path) }
    func stat(_ path: String) async throws -> RemoteEntry? { try await inner.stat(path) }
    var quarantine: FileQuarantineSource { inner.quarantine }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.read(path, to: local, quarantine: quarantine)
    }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime {
        let time = try await inner.write(local, to: path)
        afterWrite()
        return time
    }
    func write(_ local: URL, to path: String, permissions: mode_t) async throws -> RemoteFileTime {
        let time = try await inner.write(local, to: path, permissions: permissions)
        afterWrite()
        return time
    }
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime {
        let set = try await inner.setModificationTime(date, at: path)
        afterTime()
        return set
    }
    func mkdir(_ path: String) async throws { try await inner.mkdir(path) }
    func mkdir(_ path: String, permissions: mode_t) async throws { try await inner.mkdir(path, permissions: permissions) }
    func rename(_ source: String, to destination: String, replace: Bool) async throws {
        try await inner.rename(source, to: destination, replace: replace)
    }
    func rename(_ source: String, to destination: String, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?) async throws {
        beforeRename()
        try await inner.rename(source, to: destination, replace: replace, accepting: accepting)
        afterRename()
    }
    func remove(_ path: String, directory: Bool) async throws { try await inner.remove(path, directory: directory) }
    func requireExactLookup() async throws { try await inner.requireExactLookup() }
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry { try await inner.linkedFile(path, link: link) }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.readLinkedFile(path, to: local, quarantine: quarantine)
    }
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService {
        EditHookedService(inner: inner.scoped(folders), afterWrite: afterWrite, beforeRename: beforeRename, afterRename: afterRename,
                          afterTime: afterTime)
    }
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry? {
        try await inner.plannedEntry(path, listed: entry)
    }
}

/// APFS cannot simulate a byte-exact SFTP server after a normalization-only rename.
private struct RenamedEditService: RemoteTransferService {
    let sibling: String
    var current: RemoteEntry?
    var quarantine: FileQuarantineSource { .test }
    func stat(_ path: String) async throws -> RemoteEntry? { current }
    func list(_ path: String) async throws -> [RemoteEntry] {
        XCTAssertEqual(path, "/docs")
        return [RemoteEntry(name: sibling, isDirectory: false, size: 8, modified: nil)]
    }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws { throw CancellationError() }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime {
        XCTFail("Unexpected SFTP upload to \(path)")
        throw CancellationError()
    }
    func mkdir(_ path: String) async throws { XCTFail("Unexpected mkdir") }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { XCTFail("Unexpected rename") }
    func remove(_ path: String, directory: Bool) async throws { XCTFail("Unexpected removal") }
}
