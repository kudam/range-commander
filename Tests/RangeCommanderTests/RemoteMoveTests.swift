import AppKit
import CryptoKit
import XCTest
import ZIPFoundation
@testable import RangeCommander

/// F6 between a local folder and an FTP/FTPS/SFTP server (#218).
@MainActor
final class RemoteMoveTests: XCTestCase {
    func testMoveIsEnabledBetweenALocalPanelAndAnFTPOrSFTPPanelInBothDirections() async throws {
        for kind in ["ftp", "sftp"] {
            let defaults = try isolatedTestDefaults().defaults
            let model = AppModel(userDefaults: defaults)
            let local = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteMoveTests-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: local) }
            try Data("local".utf8).write(to: local.appendingPathComponent("local.txt"))

            var stop: () -> Void = {}
            defer { stop() }
            if kind == "sftp" {
                let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil, deniedRequests: [])
                stop = { server.stop() }
                try Data("seed".utf8).write(to: server.remote.appendingPathComponent("seed.txt"))
                let service = SFTPConnectionService(quarantine: .test)
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          password: "range-commander-synthetic-password", trustedHostKey: server.hostKey,
                                          rootPath: server.remote.path)
                model.rightPanel.attachSFTP(service: service, location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1",
                                                                                          port: server.port, path: server.remote.path))
            } else {
                let server = try FTPTestServer(payload: Data("seed".utf8))
                try server.start()
                stop = { server.stop() }
                let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                    backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
                let location = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: server.port)
                let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
                model.rightPanel.attachFTPReadOnly(service: service, location: location, session: session)
            }
            model.leftPanel.navigate(to: local)
            try await awaitObservation(description: "\(kind): both panels loaded") {
                !model.leftPanel.isLoading && !model.rightPanel.isLoading
            }

            // Upload direction: local panel active, server panel opposite.
            model.activePanel = .left
            let localEntry = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "local.txt" })
            model.leftPanel.selection = [localEntry.id]
            XCTAssertTrue(model.canMoveSelection, "\(kind): F6 must be enabled for an upload move")
            XCTAssertTrue(model.canPerformFileCommand(.move), "\(kind): F6 must be enabled for an upload move")

            // Download direction: server panel active, local panel opposite.
            model.activePanel = .right
            let remoteEntry = try XCTUnwrap(model.rightPanel.entries.first, "\(kind): server listing")
            model.rightPanel.selection = [remoteEntry.id]
            XCTAssertTrue(model.canMoveSelection, "\(kind): F6 must be enabled for a download move")
            XCTAssertTrue(model.canPerformFileCommand(.move), "\(kind): F6 must be enabled for a download move")
        }
    }

    func testExactRemoteAmbiguousSelectionAndPlans() async throws {
        // ProFTPD and OpenSSH share the host APFS volume. Inject both spellings at
        // the panel boundary and exercise both operation planners before server I/O.
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let panel = PanelModel(directory: f.local)
            try await awaitObservation(description: "Local panel") { !panel.isLoading }
            try attach(f, to: panel)
            try await awaitObservation(description: "Remote panel") { !panel.isLoading }
            let location = try XCTUnwrap(panel.ftpRemoteLocation ?? panel.sftpRemoteLocation)
            let pair = ["caf\u{e9}", "cafe\u{301}"].map { RemoteEntry(name: $0, isDirectory: false, size: 1, modified: nil) }
            for ascending in [true, false] {
                panel.setSortOrder(for: .name, ascending: ascending)
                for order in [pair, Array(pair.reversed())] {
                    panel.showFTPListing([order[0]], location: location, directoryPath: f.root)
                    let selected = try XCTUnwrap(panel.entries.first)
                    panel.selection = [selected.id]
                    XCTAssertEqual(panel.quickSearchPreviewID, selected.id)
                    panel.showFTPListing([order[1]], location: location, directoryPath: f.root)
                    XCTAssertTrue(panel.selection.isEmpty, "A sibling must not inherit selection")
                    panel.selection = [try XCTUnwrap(panel.entries.first).id]
                    for _ in 0..<2 {
                        panel.showFTPListing(RemoteListing(entries: order), location: location, directoryPath: f.root)
                        XCTAssertEqual(panel.skippedRemoteEntryCount, 2)
                        XCTAssertTrue(try XCTUnwrap(panel.remoteSkippedNotice).contains("Unicode"))
                        XCTAssertTrue(panel.entries.isEmpty)
                        XCTAssertNil(panel.quickSearchPreviewID)
                        XCTAssertTrue(try panel.validatedSelectedURLs().isEmpty)
                    }
                    let paths = order.map { RemotePath.child(f.root, $0.name) }
                    do {
                        _ = try await RemoteTransferEngine(service: f.service).remoteTree(paths, forDeletion: true)
                        XCTFail("F8 accepted both spellings")
                    } catch RemoteTransferError.ambiguousNames {}
                    do {
                        _ = try await move(f, sources: paths.map { try RemotePath.url($0, at: location) }, target: f.local, upload: false)
                        XCTFail("F6 accepted both spellings")
                    } catch RemoteTransferError.ambiguousNames {}
                }
            }
        }
    }

    func testExactRemoteNestedCollisionStopsBeforeChanges() async throws {
        let f = try await fixture("ftp", rawNames: true); defer { f.stop() }
        let directory = try folder("pair", in: f.remote)
        let first = directory.appendingPathComponent("caf%C3%A9")
        let second = directory.appendingPathComponent("cafe%CC%81")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let engine = RemoteTransferEngine(service: f.service)
        for deleting in [false, true] {
            do {
                _ = try await engine.remoteTree(["/pair"], forDeletion: deleting)
                XCTFail("Accepted ambiguous children")
            } catch RemoteTransferError.ambiguousNames {}
        }
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
        XCTAssertEqual(try Data(contentsOf: second), Data([2]))
        XCTAssertTrue(try XCTUnwrap(f.ftp).commands.allSatisfy { !["RETR", "DELE", "RMD"].contains($0) })
    }

    func testExactRemoteByteDistinctFTPCommands() async throws {
        // Bypass the panel to verify exact MLSD fallback, RETR and DELE on a byte-sensitive server.
        let pair = [("caf\u{e9}", "caf%C3%A9"), ("cafe\u{301}", "cafe%CC%81")]
        for order in [pair, Array(pair.reversed())] {
            for moving in [true, false] {
                let f = try await fixture("ftp", rawNames: true); defer { f.stop() }
                let recorder = try XCTUnwrap(f.ftp)
                let (name, encoded) = order[0]
                let source = f.remote.appendingPathComponent(encoded)
                let other = f.remote.appendingPathComponent(order[1].1)
                try Data("selected".utf8).write(to: source)
                try Data("other".utf8).write(to: other)
                let path = "/" + name
                if moving {
                    let location = try XCTUnwrap((f.service as? FTPTransferService)?.session.location)
                    _ = try await move(f, sources: [RemotePath.url(path, at: location)], target: f.local, upload: false)
                    XCTAssertEqual(try Data(contentsOf: f.local.appendingPathComponent(name)), Data("selected".utf8))
                } else {
                    let engine = RemoteTransferEngine(service: f.service)
                    let plan = try await engine.remoteTree([path], forDeletion: true)
                    XCTAssertEqual(plan.first?.info.size, 8)
                    try await engine.delete(plan)
                }
                let commands = recorder.pathCommands.filter { $0.hasPrefix("RETR ") || $0.hasPrefix("DELE ") }
                let expected = (moving ? ["RETR " + name] : []) + ["DELE " + path]
                XCTAssertEqual(commands.map { Data($0.utf8) }, expected.map { Data($0.utf8) })
                XCTAssertFalse(exists(source))
                XCTAssertEqual(try Data(contentsOf: other), Data("other".utf8))
            }
        }
    }

    func testExactRemotePathFieldAndParentReturn() async throws {
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let name = "caf\u{e9}"
            let path = RemotePath.child(f.root, name)
            try await f.service.mkdir(path)
            let panel = PanelModel(directory: f.local)
            try await awaitObservation(description: "Local panel") { !panel.isLoading }
            try attach(f, to: panel)
            try await awaitObservation(description: "Remote panel") { !panel.isLoading }
            panel.pathText = path
            panel.navigateFromPath()
            try await awaitObservation(description: "Typed path") { !panel.isLoading }
            XCTAssertEqual(Data(panel.directory.path.utf8), Data(path.utf8), kind)
            panel.goParent()
            try await awaitObservation(description: "Parent return") { !panel.isLoading }
            XCTAssertEqual(panel.selectedEntries.map { Data($0.name.utf8) }, [Data(name.utf8)], kind)
        }
    }

    func testExactRemoteUnicodePaths() async throws {
        for name in ["caf\u{e9}", "cafe\u{301}"] {
            XCTAssertEqual(Array(RemotePath.parent("/" + name + "/x").utf8), Array(("/" + name).utf8))
            XCTAssertEqual(Array(RemotePath.name("/" + name + "/").utf8), Array(name.utf8))
        }
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            // APFS cannot hold both spellings at once. Check each creation through the server listing.
            for name in ["caf\u{e9}", "cafe\u{301}"] {
                let path = RemotePath.child(f.root, name)
                let commandStart = f.ftp?.pathCommands.count ?? 0
                try await f.service.mkdir(path)
                let entries = try await f.service.list(f.root)
                XCTAssertTrue(entries.contains { $0.name.utf8.elementsEqual(name.utf8) }, kind)
                let renamed = path + "-new"
                try await f.service.rename(path, to: renamed, replace: false)
                let engine = RemoteTransferEngine(service: f.service)
                let plan = try await engine.remoteTree([renamed], forDeletion: true)
                try await engine.delete(plan)
                XCTAssertFalse(exists(f.remote.appendingPathComponent(name + "-new")))
                let local = f.local.appendingPathComponent("payload")
                try Data(name.utf8).write(to: local)
                _ = try await f.service.write(local, to: path)
                let panel = PanelModel(directory: f.local)
                try await awaitObservation(description: "Local panel") { !panel.isLoading }
                try attach(f, to: panel)
                try await awaitObservation(description: "Remote panel") { !panel.isLoading }
                let entry = try XCTUnwrap(panel.entries.first { $0.name.utf8.elementsEqual(name.utf8) }, kind)
                panel.selection = [entry.id]
                panel.refreshListing()
                try await awaitObservation(description: "Refresh") { !panel.isLoading }
                let selected = try panel.validatedSelectedURLs()
                XCTAssertEqual(selected.map { Data($0.path.utf8) }, [Data(path.utf8)])
                _ = try await move(f, sources: selected, target: f.local, upload: false)
                let downloaded = f.local.appendingPathComponent(name)
                XCTAssertEqual(try Data(contentsOf: downloaded), Data(name.utf8))
                XCTAssertFalse(exists(f.remote.appendingPathComponent(name)))
                try FileManager.default.removeItem(at: downloaded)
                _ = try await f.service.write(local, to: path)
                let filePlan = try await engine.remoteTree([path], forDeletion: true)
                try await engine.delete(filePlan)
                XCTAssertFalse(exists(f.remote.appendingPathComponent(name)))
                if let recorder = f.ftp {
                    let deletes = recorder.pathCommands.dropFirst(commandStart).filter { $0.hasPrefix("DELE ") }
                    XCTAssertEqual(deletes.map { Data($0.utf8) }, Array(repeating: Data(("DELE " + path).utf8), count: 2))
                }
            }
        }
    }

    func testExactRemoteFolderUpload() async throws {
        for kind in ["ftp", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            for name in ["caf\u{e9}", "cafe\u{301}"] {
                // Use the spelling supplied to the engine, avoiding fileURLWithPath's conversion.
                var components = try XCTUnwrap(URLComponents(url: f.local, resolvingAgainstBaseURL: false))
                components.path = RemotePath.child(f.local.path, name)
                let source = try XCTUnwrap(components.url)
                XCTAssertEqual(Data(source.lastPathComponent.utf8), Data(name.utf8))
                XCTAssertEqual(Darwin.mkdir(source.path, 0o700), 0)
                let bytes = Data(name.utf8)
                try bytes.write(to: source.appendingPathComponent("payload"))
                let results = try await move(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true)
                XCTAssertEqual(results.map(\.outcome), [.moved])
                XCTAssertEqual(results.map { Data($0.destination.lastPathComponent.utf8) }, [Data(name.utf8)])
                let entries = try await f.service.list(f.root)
                XCTAssertTrue(entries.contains { $0.name.utf8.elementsEqual(name.utf8) }, kind)
                let uploaded = f.remote.appendingPathComponent(name)
                XCTAssertEqual(try Data(contentsOf: uploaded.appendingPathComponent("payload")), bytes)
                XCTAssertFalse(exists(source))
                try FileManager.default.removeItem(at: uploaded)
            }
        }
    }

    func testExactRemoteFTPSyntax() async throws {
        for kind in ["ftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let recorder = try XCTUnwrap(f.ftp)
            let other = f.remote.appendingPathComponent("a")
            try Data("other".utf8).write(to: other)
            _ = try folder("d;type=a", in: f.remote)
            for name in ["a;type=i", "x%20", "x%", "x#", "x?", "d;type=a/x"] {
                let source = f.remote.appendingPathComponent(name)
                let bytes = Data("right".utf8)
                try bytes.write(to: source)
                let before = recorder.pathCommands.count
                let result = try await move(f, sources: [remotePath(f, name)], target: f.local, upload: false)
                XCTAssertEqual(result.map(\.outcome), [.moved])
                let commands = recorder.pathCommands.dropFirst(before)
                let path = RemotePath.child(f.root, name)
                XCTAssertTrue(commands.contains("RETR " + path) || commands.contains("RETR " + source.lastPathComponent), "\(kind) \(commands)")
                if name.contains("/") {
                    XCTAssertTrue(commands.contains("CWD " + RemotePath.parent(path)) || commands.contains("CWD d;type=a"), "\(commands)")
                }
                XCTAssertEqual(try Data(contentsOf: f.local.appendingPathComponent(source.lastPathComponent)), bytes, kind)
                XCTAssertFalse(exists(source))
                _ = try await f.service.write(f.local.appendingPathComponent(source.lastPathComponent), to: path)
                XCTAssertEqual(try Data(contentsOf: source), bytes)
                XCTAssertTrue(recorder.pathCommands.contains("STOR " + source.lastPathComponent))
                XCTAssertEqual(try Data(contentsOf: other), Data("other".utf8))
            }
        }
    }

    // MARK: - Transfer

    func testFilesAndFoldersMoveBothWaysWithTheirContent() async throws {
        for kind in ["ftp", "ftps", "sftp"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let tree = try makeTree(in: f.local)
            let file = f.local.appendingPathComponent("soubor.txt")
            try Data("single file".utf8).write(to: file)
            let expectedTree = try hashes(tree), expectedFile = try hash(file)

            let uploaded = try await move(f, sources: [tree, file], target: URL(fileURLWithPath: f.root), upload: true)
            XCTAssertEqual(uploaded.map(\.outcome), [.moved, .moved], kind)
            XCTAssertFalse(exists(tree), "\(kind): the uploaded folder left its source")
            XCTAssertFalse(exists(file), "\(kind): the uploaded file left its source")
            XCTAssertEqual(try hashes(f.remote.appendingPathComponent(tree.lastPathComponent)), expectedTree, kind)
            XCTAssertEqual(try hash(f.remote.appendingPathComponent(file.lastPathComponent)), expectedFile, kind)

            let back = try folder("back", in: f.local)
            let downloaded = try await move(f, sources: [tree, file].map { remotePath(f, $0.lastPathComponent) }, target: back, upload: false)
            XCTAssertEqual(downloaded.map(\.outcome), [.moved, .moved], kind)
            XCTAssertFalse(exists(f.remote.appendingPathComponent(tree.lastPathComponent)), "\(kind): the downloaded folder left the server")
            XCTAssertFalse(exists(f.remote.appendingPathComponent(file.lastPathComponent)), "\(kind): the downloaded file left the server")
            XCTAssertEqual(try hashes(back.appendingPathComponent(tree.lastPathComponent)), expectedTree, kind)
            XCTAssertEqual(try hash(back.appendingPathComponent(file.lastPathComponent)), expectedFile, kind)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: back.path).contains { $0.hasPrefix(".RangeCommander") })
        }
    }

    /// Cancelled during the second of three items: the first is moved, the second and third are
    /// whole in their source only. An upload leaves its documented staging item, as a copy does (#217).
    func testCancellingDuringTheSecondItemLeavesEveryFileWholeInExactlyOnePlace() async throws {
        for kind in ["ftp", "sftp"] {
            for uploading in [true, false] {
                let f = try await fixture(kind, slow: true); defer { f.stop() }
                let sourceDirectory = uploading ? f.local : f.remote
                let first = Data("moved first".utf8), large = Data(repeating: 0x5a, count: 8 * 1024 * 1024), last = Data("left last".utf8)
                let names = ["1-first.txt", "2-large.bin", "3-last.txt"]
                for (name, data) in zip(names, [first, large, last]) { try data.write(to: sourceDirectory.appendingPathComponent(name)) }
                let target = uploading ? URL(fileURLWithPath: f.root) : try folder("target", in: f.local)
                let destinationDirectory = uploading ? f.remote : target
                let sources = names.map { uploading ? sourceDirectory.appendingPathComponent($0) : remotePath(f, $0) }
                let relay = CancellationRelay()
                let history = OperationHistory()
                let task = Task {
                    try await self.move(f, sources: sources, target: target, upload: uploading, history: history, progress: { value in
                        let bytes = value.completedBytes ?? 0
                        if bytes > Int64(first.count) + 128 * 1024, bytes < Int64(first.count + large.count) { relay.cancel() }
                    })
                }
                relay.install { task.cancel() }
                do {
                    _ = try await task.value
                    XCTFail("\(kind) \(uploading): the move must be cancelled")
                } catch let failure as RemoteCopyExecutionFailure {
                    XCTAssertTrue(failure.wasCancelled, "\(kind) \(uploading): \(failure.message)")
                    XCTAssertEqual(failure.results.map(\.outcome), [.moved], "\(kind) \(uploading)")
                }
                let label = "\(kind) \(uploading)"
                // The moved first item has no Undo that could delete or replace it (#234).
                XCTAssertEqual(history.items.count, 0, label)
                XCTAssertFalse(exists(sourceDirectory.appendingPathComponent(names[0])), label)
                XCTAssertEqual(try Data(contentsOf: destinationDirectory.appendingPathComponent(names[0])), first, label)
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: sourceDirectory.appendingPathComponent(names[1]))), SHA256.hash(data: large), label)
                XCTAssertFalse(exists(destinationDirectory.appendingPathComponent(names[1])), label)
                XCTAssertEqual(try Data(contentsOf: sourceDirectory.appendingPathComponent(names[2])), last, label)
                XCTAssertFalse(exists(destinationDirectory.appendingPathComponent(names[2])), label)
                // The only other item: the staging name of the interrupted upload, kept as by a copy.
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: destinationDirectory.path).filter { $0.hasPrefix(".RangeCommander") }
                if uploading {
                    XCTAssertEqual(leftovers.count, 1, label)
                    XCTAssertTrue(leftovers.allSatisfy { $0.hasPrefix(".RangeCommander-upload-") }, "\(label): \(leftovers)")
                } else {
                    XCTAssertEqual(leftovers, [], label)
                }
            }
        }
    }

    func testAServerSourceThatCannotBeDeletedKeepsBothCopiesAndIsReported() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let bytes = Data("kept on the server".utf8)
            try bytes.write(to: f.remote.appendingPathComponent("a.txt"))
            try Data("not started".utf8).write(to: f.remote.appendingPathComponent("b.txt"))
            let target = try folder("target", in: f.local)
            let service = HookedRemoteService(inner: f.service, failsRemove: true)
            do {
                _ = try await move(f, sources: [remotePath(f, "a.txt"), remotePath(f, "b.txt")], target: target, upload: false, through: service)
                XCTFail("\(kind): the move must report the source it kept")
            } catch let failure as RemoteCopyExecutionFailure {
                XCTAssertFalse(failure.wasCancelled)
                XCTAssertEqual(failure.results.map(\.outcome), [.copied], kind)
                XCTAssertEqual(failure.message, RemoteTransferError.sourceKept("a.txt", RemovalRefused().localizedDescription).localizedDescription)
            }
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("a.txt")), bytes, kind)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a.txt")), bytes, kind)
            XCTAssertTrue(exists(f.remote.appendingPathComponent("b.txt")), kind)
            XCTAssertFalse(exists(target.appendingPathComponent("b.txt")), kind)
        }
    }

    /// A file changed on the server after the deletion of its tree began stays there with its new
    /// content, and the item is reported as copied, not moved (#235).
    func testAServerFileChangedDuringTheDeletionPassIsKeptAndReported() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let tree = try folder("strom", in: f.remote)
            for name in ["a.txt", "b.txt"] { try Data("original \(name)".utf8).write(to: tree.appendingPathComponent(name)) }
            let target = try folder("target", in: f.local)
            let changed = ChangedFileRecord()
            // After the first removal, another writer appends to the file not removed yet.
            let service = HookedRemoteService(inner: f.service, afterRemove: { _ in
                guard changed.claim() else { return }
                for name in ["a.txt", "b.txt"] {
                    let url = tree.appendingPathComponent(name)
                    guard let handle = try? FileHandle(forWritingTo: url) else { continue }
                    handle.seekToEndOfFile(); handle.write(Data(" and changed on the server".utf8)); try? handle.close()
                    changed.set(name)
                    return
                }
            })
            do {
                _ = try await move(f, sources: [remotePath(f, "strom")], target: target, upload: false, through: service)
                XCTFail("\(kind): the move must report the source it kept")
            } catch let failure as RemoteCopyExecutionFailure {
                XCTAssertFalse(failure.wasCancelled, kind)
                XCTAssertEqual(failure.results.map(\.outcome), [.copied], kind)
                let name = try XCTUnwrap(changed.name, kind)
                let reason = RemoteTransferError.changedDuringDeletion(RemotePath.child(RemotePath.child(f.root, "strom"), name))
                XCTAssertEqual(failure.message, RemoteTransferError.sourceKept("strom", reason.localizedDescription).localizedDescription, kind)
            }
            let name = try XCTUnwrap(changed.name, kind)
            XCTAssertEqual(try Data(contentsOf: tree.appendingPathComponent(name)),
                           Data("original \(name) and changed on the server".utf8), "\(kind): the changed file must stay on the server")
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("strom").appendingPathComponent(name)),
                           Data("original \(name)".utf8), kind)
        }
    }

    /// F8 on a server: a file whose time alone changed after the deletion began is kept with its
    /// folder, the deletion stops and the message names the file (#235).
    func testAServerFileWhoseTimeChangedDuringTheDeletionIsKeptByF8() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let tree = try folder("strom", in: f.remote)
            for name in ["a.txt", "b.txt"] { try Data("original \(name)".utf8).write(to: tree.appendingPathComponent(name)) }
            let changed = ChangedFileRecord()
            // After the first removal, the remaining file gets another time and keeps its size.
            let service = HookedRemoteService(inner: f.service, afterRemove: { _ in
                guard changed.claim() else { return }
                for name in ["a.txt", "b.txt"] {
                    let url = tree.appendingPathComponent(name)
                    guard (try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 0)],
                                                                   ofItemAtPath: url.path)) != nil else { continue }
                    changed.set(name)
                    return
                }
            })
            let engine = RemoteTransferEngine(service: service)
            let plan = try await engine.remoteTree([RemotePath.child(f.root, "strom")], forDeletion: true)
            do {
                try await engine.delete(plan)
                XCTFail("\(kind): the deletion must stop at the changed file")
            } catch let error as RemoteTransferError {
                let name = try XCTUnwrap(changed.name, kind)
                guard case .changedDuringDeletion(let path) = error else { return XCTFail("\(kind): \(error)") }
                XCTAssertEqual(path, RemotePath.child(RemotePath.child(f.root, "strom"), name), kind)
                XCTAssertTrue(error.localizedDescription.contains(path), "\(kind): \(error.localizedDescription)")
            }
            let name = try XCTUnwrap(changed.name, kind)
            XCTAssertEqual(try Data(contentsOf: tree.appendingPathComponent(name)), Data("original \(name)".utf8),
                           "\(kind): the changed file must stay on the server")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tree.path), [name], "\(kind): only the changed file stays")
        }
    }

    /// FTP checks the file once more just before DELE. A file changed after the engine's own check
    /// is kept with its new bytes, no DELE is sent and the message names it, for F8 and for the
    /// source of F6, which keeps its downloaded copy and is reported as copied (#249).
    func testAnFTPFileChangedJustBeforeItsDeletionIsKeptWithoutDELE() async throws {
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            for viaF6 in [false, true] {
                let label = "\(kind) \(viaF6 ? "F6" : "F8")"
                let f = try await fixture(kind); defer { f.stop() }
                let file = f.remote.appendingPathComponent("a.txt")
                let original = Data("original".utf8), changed = Data("original and changed on the server".utf8)
                try original.write(to: file)
                let path = RemotePath.child(f.root, "a.txt")
                // After the engine compared the file with its plan, another writer appends to it.
                let service = HookedRemoteService(inner: f.service, beforeRemove: { removed in
                    guard removed == path else { return }
                    try? changed.write(to: file)
                })
                let reason = RemoteTransferError.changedDuringDeletion(path)
                if viaF6 {
                    let target = try folder("target", in: f.local)
                    do {
                        _ = try await move(f, sources: [remotePath(f, "a.txt")], target: target, upload: false, through: service)
                        XCTFail("\(label): the move must report the source it kept")
                    } catch let failure as RemoteCopyExecutionFailure {
                        XCTAssertFalse(failure.wasCancelled, label)
                        XCTAssertEqual(failure.results.map(\.outcome), [.copied], label)
                        XCTAssertEqual(failure.message, RemoteTransferError.sourceKept("a.txt", reason.localizedDescription).localizedDescription,
                                       label)
                    }
                    XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a.txt")), original, label)
                } else {
                    let engine = RemoteTransferEngine(service: service)
                    let plan = try await engine.remoteTree([path], forDeletion: true)
                    do {
                        try await engine.delete(plan)
                        XCTFail("\(label): the deletion must stop at the changed file")
                    } catch let error as RemoteTransferError {
                        guard case .changedDuringDeletion(let reported) = error else { return XCTFail("\(label): \(error)") }
                        XCTAssertEqual(reported, path, label)
                        XCTAssertTrue(error.localizedDescription.contains(path), "\(label): \(error.localizedDescription)")
                    }
                }
                XCTAssertEqual(try? Data(contentsOf: file), changed, "\(label): the changed file must stay on the server")
                XCTAssertFalse(try XCTUnwrap(f.ftp).commands.contains("DELE"), "\(label): no DELE may be sent")
            }
        }
    }

    /// A server that reports neither size nor time (FTP without MLSD facts) still deletes a tree (#235).
    func testADeletionWithoutSizesOrTimesStillDeletesTheWholeTree() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let tree = try folder("strom", in: f.remote)
            try Data("a".utf8).write(to: tree.appendingPathComponent("a.txt"))
            let sub = try folder("podsložka", in: tree)
            try Data("b".utf8).write(to: sub.appendingPathComponent("b.txt"))
            let service = HookedRemoteService(inner: f.service, withoutSizesOrTimes: true)
            let engine = RemoteTransferEngine(service: service)
            let plan = try await engine.remoteTree([RemotePath.child(f.root, "strom")], forDeletion: true)
            XCTAssertTrue(plan.allSatisfy { $0.info.size == nil && $0.info.modified == nil }, kind)
            try await engine.delete(plan)
            XCTAssertFalse(exists(tree), "\(kind): the whole tree must be deleted")
        }
    }

    /// An item kept in both places is reported as copied, also when its destination got a new
    /// name, and the row's summary does not count it as moved.
    func testAnItemWhoseSourceWasKeptIsNotCountedAsMoved() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        try Data("from the server".utf8).write(to: f.remote.appendingPathComponent("a.txt"))
        let target = try folder("target", in: f.local)
        try Data("already here".utf8).write(to: target.appendingPathComponent("a.txt"))
        let service = HookedRemoteService(inner: f.service, failsRemove: true)
        var kept: [CopyItemResult] = []
        do {
            _ = try await move(f, sources: [remotePath(f, "a.txt")], target: target, upload: false, through: service,
                               conflict: { _ in CopyConflictDecision(choice: .keepBoth) })
            XCTFail("The move must report the source it kept")
        } catch let failure as RemoteCopyExecutionFailure {
            kept = failure.results
        }
        XCTAssertEqual(kept.map(\.outcome), [.copied])
        XCTAssertEqual(kept.first?.destination.lastPathComponent, "a (2).txt")
        XCTAssertTrue(exists(f.remote.appendingPathComponent("a.txt")))
        XCTAssertTrue(exists(target.appendingPathComponent("a (2).txt")))

        let moved = CopyItemResult(source: URL(fileURLWithPath: "/b.txt"), destination: target.appendingPathComponent("b.txt"), outcome: .moved)
        let row = CompletedTransfer(id: UUID(), title: L10n.string("toolbar.move"), detail: "", outcome: .failed, completedAt: Date(),
                                    copyResults: [moved] + kept, isMove: true)
        XCTAssertEqual(row.copySummary, L10n.string("transfers.moveSummary", 1, 0, 0))
    }

    func testALocalSourceChangedDuringItsUploadStaysAndIsReported() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let changed = f.local.appendingPathComponent("a.txt"), untouched = f.local.appendingPathComponent("b.txt")
            let original = Data("read by the upload".utf8)
            try original.write(to: changed)
            try Data("not started".utf8).write(to: untouched)
            let service = HookedRemoteService(inner: f.service, afterWrite: { local in
                guard local.lastPathComponent == "a.txt", let handle = try? FileHandle(forWritingTo: local) else { return }
                handle.seekToEndOfFile(); handle.write(Data(" and changed".utf8)); try? handle.close()
            })
            do {
                _ = try await move(f, sources: [changed, untouched], target: URL(fileURLWithPath: f.root), upload: true, through: service)
                XCTFail("\(kind): the move must report the source it kept")
            } catch let failure as RemoteCopyExecutionFailure {
                XCTAssertFalse(failure.wasCancelled)
                XCTAssertEqual(failure.results.map(\.outcome), [.copied], kind)
                XCTAssertTrue(failure.message.contains("a.txt"), failure.message)
            }
            XCTAssertEqual(try Data(contentsOf: changed), original + Data(" and changed".utf8), kind)
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("a.txt")), original, kind)
            XCTAssertTrue(exists(untouched), kind)
            XCTAssertFalse(exists(f.remote.appendingPathComponent("b.txt")), kind)
        }
    }

    func testASkippedConflictStaysInItsSourceAndLeavesTheDestination() async throws {
        for kind in ["ftp", "sftp"] {
            for uploading in [true, false] {
                let f = try await fixture(kind); defer { f.stop() }
                let sourceDirectory = uploading ? f.local : f.remote
                let target = uploading ? URL(fileURLWithPath: f.root) : try folder("target", in: f.local)
                let destinationDirectory = uploading ? f.remote : target
                let new = Data("source".utf8), old = Data("existing destination".utf8), other = Data("moved".utf8)
                try new.write(to: sourceDirectory.appendingPathComponent("conflict.txt"))
                try old.write(to: destinationDirectory.appendingPathComponent("conflict.txt"))
                try other.write(to: sourceDirectory.appendingPathComponent("other.txt"))
                let sources = ["conflict.txt", "other.txt"].map { uploading ? sourceDirectory.appendingPathComponent($0) : remotePath(f, $0) }
                let results = try await move(f, sources: sources, target: target, upload: uploading, conflict: { _ in CopyConflictDecision(choice: .skip) })
                let label = "\(kind) \(uploading)"
                XCTAssertEqual(results.map(\.outcome), [.skipped, .moved], label)
                XCTAssertEqual(try Data(contentsOf: sourceDirectory.appendingPathComponent("conflict.txt")), new, label)
                XCTAssertEqual(try Data(contentsOf: destinationDirectory.appendingPathComponent("conflict.txt")), old, label)
                XCTAssertFalse(exists(sourceDirectory.appendingPathComponent("other.txt")), label)
                XCTAssertEqual(try Data(contentsOf: destinationDirectory.appendingPathComponent("other.txt")), other, label)
            }
        }
    }

    /// A selected server link is refused before anything changes: a copy downloads it as its target
    /// file (#190), whose size an FTP server does not report, so the move could not check it.
    /// The link, its target and the destination stay as they were.
    func testMovingASelectedLinkIsRefusedBeforeAnythingChanges() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let fileManager = FileManager.default
            let payload = Data((0..<(96 * 1024)).map { UInt8($0 % 239) })
            let data = f.remote.appendingPathComponent("data.bin")
            try payload.write(to: data)
            let site = try folder("site", in: f.remote)
            try Data("keep".utf8).write(to: site.appendingPathComponent("index.html"))
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("alias.bin").path, withDestinationPath: "data.bin")
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("www").path, withDestinationPath: "site")
            try Data("first".utf8).write(to: f.remote.appendingPathComponent("first.txt"))
            let target = try folder("target", in: f.local)

            for name in ["alias.bin", "www"] {
                do {
                    _ = try await move(f, sources: [remotePath(f, "first.txt"), remotePath(f, name)], target: target, upload: false)
                    XCTFail("\(kind): the link \(name) must not be moved")
                } catch let failure as RemoteCopyExecutionFailure {
                    XCTAssertEqual(failure.message, L10n.string("remote.move.link", name), kind)
                    XCTAssertEqual(failure.results, [], kind)
                }
            }
            XCTAssertEqual(try fileManager.destinationOfSymbolicLink(atPath: f.remote.appendingPathComponent("alias.bin").path), "data.bin", kind)
            XCTAssertEqual(try fileManager.destinationOfSymbolicLink(atPath: f.remote.appendingPathComponent("www").path), "site", kind)
            XCTAssertEqual(try Data(contentsOf: data), payload, kind)
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: site.path), ["index.html"], kind)
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("first.txt")), Data("first".utf8), kind)
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: target.path), [], kind)
        }
    }

    /// A link inside a selected server folder is refused before anything changes, as a copy refuses
    /// it, so the other selected items are not moved either.
    func testALinkInsideAServerFolderIsRefusedBeforeAnyItemMoves() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let plain = Data("not moved".utf8)
            try plain.write(to: f.remote.appendingPathComponent("0-plain.txt"))
            let tree = try folder("T-link", in: f.remote)
            try Data("inside".utf8).write(to: tree.appendingPathComponent("inside.txt"))
            try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("ln").path, withDestinationPath: "inside.txt")
            let target = try folder("target", in: f.local)
            do {
                _ = try await move(f, sources: [remotePath(f, "0-plain.txt"), remotePath(f, "T-link")], target: target, upload: false)
                XCTFail("\(kind): a folder with a link inside must not be moved")
            } catch let failure as RemoteCopyExecutionFailure {
                XCTAssertFalse(failure.wasCancelled, kind)
                XCTAssertEqual(failure.results, [], kind)
                XCTAssertEqual(failure.message, RemoteTransferError.unsupportedEntry(RemotePath.child(RemotePath.child(f.root, "T-link"), "ln")).localizedDescription, kind)
            }
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("0-plain.txt")), plain, kind)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: tree.appendingPathComponent("ln").path), "inside.txt", kind)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [], kind)
        }
    }

    /// F6 through the model: a confirmation that says the move cannot be undone, and a Move row without Undo.
    func testF6MovesThroughTheModelWithAnIrreversibleConfirmationAndNoUndo() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let model = AppModel(userDefaults: try isolatedDefaults())
        var prompts: [TransferConfirmation] = []
        model.transferConfirmationPresenter = { prompt in prompts.append(prompt); return prompt.destination.path }
        let file = f.local.appendingPathComponent("f6.txt")
        let bytes = Data("moved with F6".utf8)
        try bytes.write(to: file)
        model.leftPanel.navigate(to: f.local)
        try attach(f, to: model.rightPanel)
        try await awaitObservation(description: "panels loaded") { !model.leftPanel.isLoading && !model.rightPanel.isLoading }

        model.activePanel = .left
        model.leftPanel.selection = [try XCTUnwrap(model.leftPanel.entries.first { $0.name == "f6.txt" }).id]
        XCTAssertTrue(model.canPerformFileCommand(.move))
        model.performFileCommand(.move)
        try await finish(model)
        XCTAssertEqual(prompts.last?.kind, .move)
        XCTAssertTrue(try XCTUnwrap(prompts.last).summary.contains(L10n.string("transfer.confirm.moveNoUndo")))
        XCTAssertFalse(exists(file))
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("f6.txt")), bytes)
        var row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(row.outcome, .completed, row.detail)
        XCTAssertEqual(row.title, L10n.string("toolbar.move"))
        XCTAssertTrue(row.isMove)
        XCTAssertNil(row.originTransferID, "A server move has no Undo")
        XCTAssertFalse(row.canUndo(in: model.history))

        try await awaitObservation(description: "server panel reloaded") {
            !model.rightPanel.isLoading && model.rightPanel.entries.contains { $0.name == "f6.txt" }
        }
        model.activePanel = .right
        model.rightPanel.selection = [try XCTUnwrap(model.rightPanel.entries.first { $0.name == "f6.txt" }).id]
        model.performFileCommand(.move)
        try await finish(model)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertTrue(try XCTUnwrap(prompts.last).summary.contains(L10n.string("transfer.confirm.moveNoUndo")))
        XCTAssertFalse(exists(f.remote.appendingPathComponent("f6.txt")))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(row.outcome, .completed, row.detail)
        XCTAssertEqual(row.title, L10n.string("toolbar.move"))
        XCTAssertNil(row.originTransferID)

        // Both languages say it; a local move, which has Undo, does not.
        for language in ["cs", "en"] {
            let text = L10n.string("transfer.confirm.moveNoUndo", locale: Locale(identifier: language))
            XCTAssertNotEqual(text, "transfer.confirm.moveNoUndo", language)
        }
        let local = TransferConfirmation(kind: .move, entries: [try FileEntry(url: f.local)], destination: f.local)
        XCTAssertFalse(local.summary.contains(L10n.string("transfer.confirm.moveNoUndo")))
    }

    /// #234: F6 from a server leaves no global Undo for the moved file. An earlier entry still runs, and
    /// ⌘Z does not touch the only copy of the moved file.
    func testGlobalUndoAfterF6FromAServerRunsTheEarlierEntryAndKeepsTheMovedFile() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let model = AppModel(previewService: InertPreviewService(), userDefaults: try isolatedDefaults(), fileOperationCalls: isolatedTrashCalls())
        model.transferConfirmationPresenter = { prompt in prompt.destination.path }
        let bytes = Data("moved from the server with F6".utf8)
        try bytes.write(to: f.remote.appendingPathComponent("f6.txt"))
        let marker = f.local.appendingPathComponent("earlier.txt")
        try Data("earlier".utf8).write(to: marker)
        model.history.record("earlier", paths: [marker]) { try FileManager.default.removeItem(at: marker) }
        model.leftPanel.navigate(to: f.local)
        try attach(f, to: model.rightPanel)
        try await awaitObservation(description: "panels loaded") {
            !model.leftPanel.isLoading && !model.rightPanel.isLoading && model.rightPanel.entries.contains { $0.name == "f6.txt" }
        }

        model.activePanel = .right
        model.rightPanel.selection = [try XCTUnwrap(model.rightPanel.entries.first { $0.name == "f6.txt" }).id]
        model.performFileCommand(.move)
        try await finish(model)
        let moved = f.local.appendingPathComponent("f6.txt")
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        XCTAssertFalse(exists(f.remote.appendingPathComponent("f6.txt")))
        XCTAssertEqual(model.history.items.map(\.description), ["earlier"], "F6 from a server must not record an Undo")

        model.undo()
        await model.fileOperationTask?.value
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(exists(marker), "The earlier entry runs")
        XCTAssertEqual(try Data(contentsOf: moved), bytes, "Global Undo must not delete the only copy")
        XCTAssertFalse(exists(f.remote.appendingPathComponent("f6.txt")))
        XCTAssertFalse(model.history.canUndo)
    }

    /// #234: a move that replaced a local file offers no Undo that would return the old file and delete
    /// the moved one. Entries recorded before it keep working.
    func testMoveFromAServerThatReplacedALocalFileRecordsNoUndo() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let history = OperationHistory()
            let marker = f.local.appendingPathComponent("earlier.txt")
            try Data("earlier".utf8).write(to: marker)
            history.record("earlier", paths: [marker]) { try FileManager.default.removeItem(at: marker) }
            let target = try folder("target", in: f.local)
            let fresh = Data("new on the server".utf8), replacing = Data("replaces the local file".utf8)
            try fresh.write(to: f.remote.appendingPathComponent("new.txt"))
            try replacing.write(to: f.remote.appendingPathComponent("replace.txt"))
            try Data("old local".utf8).write(to: target.appendingPathComponent("replace.txt"))

            let results = try await move(f, sources: [remotePath(f, "new.txt"), remotePath(f, "replace.txt")], target: target,
                                         upload: false, history: history, conflict: { _ in CopyConflictDecision(choice: .replace) })
            XCTAssertEqual(results.map(\.outcome), [.moved, .replaced], kind)
            XCTAssertEqual(history.items.map(\.description), ["earlier"], kind)

            try history.undo()
            XCTAssertFalse(exists(marker), kind)
            XCTAssertFalse(history.canUndo, kind)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("new.txt")), fresh, kind)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("replace.txt")), replacing, kind)
            XCTAssertFalse(exists(f.remote.appendingPathComponent("new.txt")), kind)
            XCTAssertFalse(exists(f.remote.appendingPathComponent("replace.txt")), kind)
        }
    }

    /// #234: F5 from a server keeps its Undo, because the source stays on the server.
    func testCopyFromAServerKeepsItsUndo() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let history = OperationHistory()
        let target = try folder("target", in: f.local)
        let bytes = Data("copied from the server with F5".utf8)
        try bytes.write(to: f.remote.appendingPathComponent("copy.txt"))
        let request = RemoteCopyRequest(service: f.service, uploading: false, paths: [remotePath(f, "copy.txt")], target: target,
            location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1"),
            localIdentities: [try FileObjectIdentity.capture(at: target)], sourceTabID: UUID(), destinationTabID: UUID())
        let results = try await RemoteTransferEngine(service: f.service).copy(
            request, runner: SafeFileOperations(history: history, calls: isolatedTrashCalls()), progress: { _ in },
            conflict: { _ in CopyConflictDecision(choice: .cancel) })
        XCTAssertEqual(results.map(\.outcome), [.copied])
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("copy.txt")), bytes)
        XCTAssertEqual(history.items.count, 1)

        try history.undo()
        XCTAssertFalse(exists(target.appendingPathComponent("copy.txt")))
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("copy.txt")), bytes)
    }

    // MARK: - Availability and messages

    func testServerToServerAndArchivePanelsKeepMoveUnavailableWithTheirReasons() async throws {
        let model = AppModel(userDefaults: try isolatedDefaults())
        attachOfflineFTP(to: model.leftPanel)
        attachOfflineFTP(to: model.rightPanel)
        model.activePanel = .left
        model.leftPanel.selection = [try XCTUnwrap(model.leftPanel.entries.first).id]
        XCTAssertFalse(model.canMoveSelection)
        XCTAssertFalse(model.canPerformFileCommand(.move))
        let serverToServer = L10n.string("remote.move.serverToServer")
        XCTAssertEqual(model.fileCommandDisabledReason(.move), serverToServer)
        model.moveSelection()
        XCTAssertEqual(model.errorMessage, serverToServer)
        XCTAssertTrue(L10n.string("remote.move.serverToServer", locale: Locale(identifier: "cs")).contains("Přesun mezi servery není podporován"))
        XCTAssertTrue(L10n.string("remote.move.serverToServer", locale: Locale(identifier: "en")).contains("Moving between servers is not supported"))

        let root = try temporaryFolder()
        let zip = root.appendingPathComponent("set.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        let inside = Data("inside".utf8)
        try archive.addEntry(with: "file.txt", type: .file, uncompressedSize: Int64(inside.count), compressionMethod: .none) { offset, count in
            inside.subdata(in: Int(offset)..<min(inside.count, Int(offset) + count))
        }
        let local = AppModel(userDefaults: try isolatedDefaults())
        local.leftPanel.navigate(to: root)
        try await awaitObservation(description: "folder loaded") { !local.leftPanel.isLoading }
        local.leftPanel.enterArchive(at: zip)
        try await awaitObservation(description: "archive opened") {
            local.leftPanel.isBrowsingArchive && local.leftPanel.archiveBrowser?.isLoading == false && !local.leftPanel.isLoading
        }
        attachOfflineFTP(to: local.rightPanel)
        local.activePanel = .left
        XCTAssertFalse(local.canMoveSelection)
        XCTAssertEqual(local.fileCommandDisabledReason(.move), L10n.string("archive.panel.unavailable"))
        local.activePanel = .right
        local.rightPanel.selection = [try XCTUnwrap(local.rightPanel.entries.first).id]
        XCTAssertFalse(local.canMoveSelection)
        XCTAssertEqual(local.fileCommandDisabledReason(.move), L10n.string("command.disabled.archiveTarget"))
    }

    func testNoMessageOnAServerPanelMentionsSMB() async throws {
        for language in ["cs", "en"] {
            XCTAssertFalse(L10n.string("error.remoteWriteDenied", locale: Locale(identifier: language)).contains("SMB"), language)
            XCTAssertTrue(L10n.string("smb.error.writeDenied", locale: Locale(identifier: language)).contains("SMB"), language)
        }
        for kind in ["ftp", "sftp"] {
            let model = AppModel(userDefaults: try isolatedDefaults())
            let local = try temporaryFolder()
            model.rightPanel.navigate(to: local)
            if kind == "ftp" { attachOfflineFTP(to: model.leftPanel) }
            else {
                model.leftPanel.attachSFTP(service: SFTPConnectionService(quarantine: .test),
                                           location: try RemoteLocation(scheme: .sftp, host: "sftp.example.test", port: 22, path: "/"))
            }
            model.activePanel = .left
            let actions: [(String, () -> Void)] = [
                ("createArchive", { model.createArchive() }),
                ("extractArchiveSelection", { model.extractArchiveSelection() }),
                ("openBatchRenameSheet", { model.openBatchRenameSheet() }),
                ("startCreateArchive", { model.startCreateArchive(sources: [local], format: .zip, destination: local, panelID: .left) }),
            ]
            for (name, action) in actions {
                model.errorMessage = nil
                action()
                let message = try XCTUnwrap(model.errorMessage, "\(kind) \(name)")
                XCTAssertFalse(message.contains("SMB"), "\(kind) \(name): \(message)")
            }
            model.errorMessage = nil
            for command in AppShortcuts.Command.functionBarCommands {
                XCTAssertFalse(model.fileCommandDisabledReason(command)?.contains("SMB") ?? false, "\(kind) \(command)")
            }
            XCTAssertEqual(model.writeDeniedMessage(model.leftPanel), L10n.string("error.remoteWriteDenied"))
        }
        // A real SMB panel keeps its own text.
        let model = AppModel(userDefaults: try isolatedDefaults())
        model.leftPanel.attachSMBReadOnly(at: try temporaryFolder(), label: "SMB", location: try RemoteLocation(scheme: .smb, host: "smb.example.test", path: "/share"))
        XCTAssertEqual(model.writeDeniedMessage(model.leftPanel), SMBConnectionError.remoteWriteDenied.localizedDescription)
    }

    // MARK: - Support

    private func finish(_ model: AppModel) async throws {
        await model.transferConfirmationTask?.value
        let task = try XCTUnwrap(model.fileOperationTask, "The confirmed move must start")
        await task.value
        XCTAssertNil(model.mutationState)
        XCTAssertNil(model.errorMessage)
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let defaults = try isolatedTestDefaults().defaults
        return defaults
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RemoteMoveTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func attachOfflineFTP(to panel: PanelModel) {
        let location = try! RemoteLocation(scheme: .ftps, host: "ftp.example.test")
        panel.attachFTPReadOnly(service: FTPConnectionService(backend: UnavailableFTPTransportBackend()), location: location,
                                session: RemoteSession(location: location),
                                initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 1, modified: nil)])
    }

    private func move(_ f: Fixture, sources: [URL], target: URL, upload: Bool, through wrapper: (any RemoteTransferService)? = nil,
                      history: OperationHistory? = nil,
                      progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in },
                      conflict: @escaping RemoteConflictResolver = { _ in CopyConflictDecision(choice: .cancel) }) async throws -> [CopyItemResult] {
        let service = wrapper ?? f.service
        let request = RemoteCopyRequest(service: service, uploading: upload, paths: sources, target: target,
            location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1"),
            localIdentities: try (upload ? sources : [target]).map { try FileObjectIdentity.capture(at: $0) },
            sourceTabID: UUID(), destinationTabID: UUID(), isMove: true)
        return try await RemoteTransferEngine(service: service).copy(request, runner: SafeFileOperations(history: history ?? OperationHistory(), calls: isolatedTrashCalls()),
                                                                     progress: progress, conflict: conflict)
    }

    private func remotePath(_ f: Fixture, _ name: String) -> URL { URL(fileURLWithPath: RemotePath.child(f.root, name)) }
    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
    private func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
    private func hashes(_ root: URL) throws -> [String: String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var result: [String: String] = [:]
        for case let url as URL in enumerator {
            let relative = String(url.path.dropFirst(root.path.count))
            result[relative] = try RemoteTransferEngine.localInfo(url).isDirectory ? "directory" : try hash(url)
        }
        XCTAssertFalse(result.isEmpty)
        return result
    }
    private func makeTree(in directory: URL) throws -> URL {
        let root = try folder("Strom žluťoučký", in: directory)
        let sub = try folder("podsložka", in: root)
        _ = try folder("prázdná", in: sub)
        try Data((0..<(512 * 1024)).map { UInt8($0 % 251) }).write(to: sub.appendingPathComponent("data-č.bin"))
        try Data("hello".utf8).write(to: root.appendingPathComponent("ahoj.txt"))
        return root
    }
    private func folder(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private struct Fixture {
        let service: any RemoteTransferService
        let root: String
        let local: URL
        let remote: URL
        let ftp: (any FTPCommandRecorder)?
        let sftp: SFTPTestServer?
        let sftpService: SFTPConnectionService?
        func stop() { ftp?.stopServer(); sftp?.stop() }
    }

    private func attach(_ f: Fixture, to panel: PanelModel) throws {
        if let service = f.sftpService, let server = f.sftp {
            panel.attachSFTP(service: service, location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: server.remote.path))
        } else {
            let transfer = try XCTUnwrap(f.service as? FTPTransferService)
            panel.attachFTPReadOnly(service: transfer.service, location: transfer.session.location, session: transfer.session)
        }
    }

    /// Local servers from the test suite only, with disposable folders that they create.
    private func fixture(_ kind: String, slow: Bool = false, rawNames: Bool = false) async throws -> Fixture {
        if kind == "sftp" {
            let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil, deniedRequests: [])
            let service = SFTPConnectionService(quarantine: .test)
            do {
                try await service.connect(host: "127.0.0.1", port: server.port, username: server.username,
                                          password: "range-commander-synthetic-password", trustedHostKey: server.hostKey, rootPath: server.remote.path)
            } catch { server.stop(); throw error }
            return Fixture(service: SFTPTransferService(service: service), root: server.remote.path, local: server.local,
                           remote: server.remote, ftp: nil, sftp: server, sftpService: service)
        }
        if ProFTPDTestServer.kinds.contains(kind) {
            let server = try ProFTPDTestServer()
            let transfer = try await server.connect(kind)
            return Fixture(service: transfer, root: server.remote.path, local: server.local, remote: server.remote,
                           ftp: server, sftp: nil, sftpService: nil)
        }
        let server = try FTPTestServer(payload: Data("seed".utf8), slow: slow, noMLST: rawNames, rawPercentNames: rawNames)
        try server.start()
        let local = try folder("local", in: URL(fileURLWithPath: server.fixturePath))
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true),
                                           backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let location = try RemoteLocation(scheme: kind == "ftp" ? .ftp : .ftps, host: "127.0.0.1", port: server.port)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        return Fixture(service: FTPTransferService(service: service, session: session), root: "/", local: local,
                       remote: server.remote, ftp: server, sftp: nil, sftpService: nil)
    }
}

private final class CancellationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var requested = false
    func install(_ action: @escaping () -> Void) { lock.lock(); self.action = action; let requested = requested; lock.unlock(); if requested { action() } }
    func cancel() { lock.lock(); let first = !requested; requested = true; let action = action; lock.unlock(); if first { action?() } }
}

/// The file the `afterRemove` hook changed, claimed once.
private final class ChangedFileRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var changed: String?
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !claimed; claimed = true; return first }
    func set(_ name: String) { lock.lock(); changed = name; lock.unlock() }
    var name: String? { lock.lock(); defer { lock.unlock() }; return changed }
}

private struct RemovalRefused: LocalizedError {
    var errorDescription: String? { "The test server refused the removal." }
}

/// Delegates to a server service. It can refuse every removal, run `afterWrite` after each upload,
/// run `afterRemove` after each removal, or report entries without size and time.
private struct HookedRemoteService: RemoteTransferService {
    let inner: any RemoteTransferService
    var failsRemove = false
    var afterWrite: (@Sendable (URL) -> Void)?
    /// Runs after each successful removal, with the removed path.
    var afterRemove: (@Sendable (String) -> Void)?
    /// Runs before each removal is passed on, after the engine's own check, with its path.
    var beforeRemove: (@Sendable (String) -> Void)?
    /// Strips `size` and `modified`, as a server that does not report them.
    var withoutSizesOrTimes = false
    private func reported(_ entry: RemoteEntry?) -> RemoteEntry? {
        guard withoutSizesOrTimes, let entry else { return entry }
        return RemoteEntry(name: entry.name, isDirectory: entry.isDirectory, size: nil, modified: nil, isRegularFile: entry.isRegularFile,
                           isSymbolicLink: entry.isSymbolicLink, permissions: entry.permissions)
    }
    func list(_ path: String) async throws -> [RemoteEntry] { try await inner.list(path).compactMap(reported) }
    func stat(_ path: String) async throws -> RemoteEntry? { reported(try await inner.stat(path)) }
    var quarantine: FileQuarantineSource { inner.quarantine }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.read(path, to: local, quarantine: quarantine)
    }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime {
        let time = try await inner.write(local, to: path)
        afterWrite?(local)
        return time
    }
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime { try await inner.setModificationTime(date, at: path) }
    func mkdir(_ path: String) async throws { try await inner.mkdir(path) }
    func mkdir(_ path: String, permissions: mode_t) async throws { try await inner.mkdir(path, permissions: permissions) }
    func rename(_ source: String, to destination: String, replace: Bool) async throws {
        try await inner.rename(source, to: destination, replace: replace)
    }
    func remove(_ path: String, directory: Bool) async throws { try await remove(path, directory: directory, expected: nil) }
    func remove(_ path: String, directory: Bool, expected: RemoteEntry?) async throws {
        if failsRemove { throw RemovalRefused() }
        beforeRemove?(path)
        try await inner.remove(path, directory: directory, expected: expected)
        afterRemove?(path)
    }
    func requireExactLookup() async throws { try await inner.requireExactLookup() }
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry { try await inner.linkedFile(path, link: link) }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.readLinkedFile(path, to: local, quarantine: quarantine)
    }
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService {
        HookedRemoteService(inner: inner.scoped(folders), failsRemove: failsRemove, afterWrite: afterWrite, afterRemove: afterRemove,
                            beforeRemove: beforeRemove, withoutSizesOrTimes: withoutSizesOrTimes)
    }
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry? {
        reported(try await inner.plannedEntry(path, listed: entry))
    }
}
