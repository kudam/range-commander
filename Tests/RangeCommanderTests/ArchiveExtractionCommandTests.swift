import AppKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// #196: whole-archive extraction commands for every browsable format, an own folder for loose
/// items, several archives in one operation, a confirmation that it cannot be undone, and stored
/// dates in the archive panel. Only disposable folders created here are written.
extension RangeCommanderTests {
    func testArchiveExtractionEligibilityFollowsBrowsableExtensions() {
        func file(_ name: String) -> FileEntry {
            FileEntry(remoteURL: URL(fileURLWithPath: "/tmp/rc-196/" + name), name: name, isDirectory: false, size: 1, modified: nil)
        }
        func eligible(_ entries: [FileEntry], remote: Bool = false, inArchive: Bool = false) -> [String] {
            FileContextMenuEligibility.extractableArchiveURLs(for: entries, isRemoteReadOnly: remote, isBrowsingArchive: inArchive)
                .map(\.lastPathComponent)
        }
        for name in ["a.zip", "a.7z", "a.rar", "a.tar.xz", "a.jar", "a.tar", "a.tar.gz", "a.tgz", "a.tar.bz2", "a.txz", "A.7Z"] {
            XCTAssertEqual(eligible([file(name)]), [name], name)
        }
        XCTAssertEqual(eligible([file("a.zip"), file("b.7z"), file("c.rar")]), ["a.zip", "b.7z", "c.rar"])
        // #180: ZIP-based documents are not entered and get no extraction either.
        for name in ["a.docx", "a.xlsx", "a.epub", "a.txt"] { XCTAssertEqual(eligible([file(name)]), [], name) }
        XCTAssertEqual(eligible([file("a.zip"), file("notes.txt")]), [])
        XCTAssertEqual(eligible([]), [])
        let folder = FileEntry(remoteURL: URL(fileURLWithPath: "/tmp/rc-196/folder.zip"), name: "folder.zip",
                               isDirectory: true, size: nil, modified: nil)
        XCTAssertEqual(eligible([folder]), [])
        XCTAssertEqual(eligible([file("a.zip")], remote: true), [])
        XCTAssertEqual(eligible([file("a.zip")], inArchive: true), [])
        let remote = FileEntry(remoteURL: URL(string: "sftp://host/a.zip")!, name: "a.zip", isDirectory: false, size: 1, modified: nil)
        XCTAssertEqual(eligible([remote]), [])
    }

    func testArchiveExtractionOfLooseItemsCreatesFolderNamedAfterArchive() async throws {
        let root = try temporaryDirectory()
        let archive = try await makeExtractionArchive(in: root, named: "pair.tar.gz", format: .tarGz,
                                                      files: ["a.txt": "a", "b.txt": "b"])
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let model = AppModel(previewService: InertPreviewService(), archiveService: SystemArchiveService(),
                             userDefaults: isolatedSessionDefaults())
        failOnPrompt()

        model.startExtractArchive(archive: archive, destination: destination)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try extractionListing(destination), ["pair"])
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("pair/a.txt"), encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("pair/b.txt"), encoding: .utf8), "b")
    }

    /// #213: a destination opened through a link (`alias -> dest`) is extracted into by its real
    /// folder, resolved once; the link itself stays a link and leads where it did.
    func testArchiveExtractionIntoAFolderOpenedThroughALinkUsesTheRealFolder() async throws {
        let root = try temporaryDirectory()
        let archives = root.appendingPathComponent("archives", isDirectory: true)
        try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: false)
        let pair = try await makeExtractionArchive(in: archives, named: "pair.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
        let note = try await makeExtractionArchive(in: archives, named: "note.tar", format: .tar, files: ["note.txt": "n"])
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: destination.path)
        let model = AppModel(previewService: InertPreviewService(), archiveService: SystemArchiveService(),
                             userDefaults: isolatedSessionDefaults())
        failOnPrompt()

        model.startExtractArchives([pair, note], destination: alias)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try extractionListing(destination), ["note.txt", "pair"])
        XCTAssertEqual(try extractionListing(destination.appendingPathComponent("pair")), ["a.txt", "b.txt"])
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("pair/a.txt"), encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("note.txt"), encoding: .utf8), "n")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), destination.path)
        XCTAssertEqual(try extractionListing(root), ["alias", "archives", "dest"])
    }

    func testArchiveExtractionAsksOnceThatItCannotBeUndoneAndCancelCreatesNothing() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let archive = try await makeExtractionArchive(in: left, named: "pair.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
        try await selectExtractionEntries([archive], in: model.leftPanel)
        var alerts: [(title: String, text: String, buttons: [String])] = []
        AppModel.runPrompt = { alert in
            alerts.append((alert.messageText, alert.informativeText, alert.buttons.map(\.title)))
            return .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchiveFromPanel(archive, source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertEqual(alerts.count, 1)
        let text = try XCTUnwrap(alerts.first?.text)
        XCTAssertTrue(text.contains(L10n.string("archive.extract.irreversible")), text)
        XCTAssertTrue(text.contains("pair.zip"), text)
        XCTAssertTrue(text.contains(right.path), text)
        XCTAssertEqual(alerts.first?.buttons, [L10n.string("toolbar.extract"), L10n.string("dialog.cancel")])
        XCTAssertEqual(try extractionListing(right), [])
        XCTAssertNil(model.errorMessage)

        // The same command extracts once the question is answered with Extract.
        AppModel.runPrompt = { alert in
            alerts.append((alert.messageText, alert.informativeText, alert.buttons.map(\.title)))
            return .alertFirstButtonReturn
        }
        model.extractArchiveFromPanel(archive, source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)
        XCTAssertEqual(alerts.count, 2)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try extractionListing(right), ["pair"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("pair")), ["a.txt", "b.txt"])
    }

    func testArchiveExtractionConfirmationNamesTwentyArchivesAndCountsTheRest() {
        let archives = (1...22).map { URL(fileURLWithPath: "/tmp/rc-196/archive-\($0).zip") }
        let destination = URL(fileURLWithPath: "/tmp/rc-196/out", isDirectory: true)
        let text = AppModel.archiveExtractionConfirmation(archives, destination: destination)
        XCTAssertTrue(text.contains(destination.path))
        XCTAssertTrue(text.contains("archive-20.zip"))
        XCTAssertFalse(text.contains("archive-21.zip"))
        XCTAssertTrue(text.contains(L10n.string("archive.extract.confirmMore", 2)))
        XCTAssertTrue(text.hasSuffix(L10n.string("archive.extract.irreversible")))
    }

    func testArchiveExtractionFolderNameDropsArchiveSuffixes() {
        let cases = ["foo.tar.gz": "foo", "foo.tgz": "foo", "foo.tar.xz": "foo", "foo.zip": "foo", "foo.7z": "foo",
                     "foo.rar": "foo", "foo.jar": "foo", "foo.tar": "foo", "foo.tar.bz2": "foo", "foo.txz": "foo",
                     "Foo.TAR.GZ": "Foo", "my.backup.tar.bz2": "my.backup", "report.docx": "report", "noext": "noext",
                     ".hidden.zip": "hidden", ".zip": "zip", "..zip": "zip", "Žluťoučký kůň.7z": "Žluťoučký kůň"]
        for (archive, folder) in cases {
            XCTAssertEqual(ArchiveExtractionNaming.folderName(forArchive: archive), folder, archive)
        }
        XCTAssertEqual(ArchiveExtractionNaming.folderName(forArchive: "..."), L10n.string("archive.create.defaultName"))
    }

    func testArchiveExtractionOwnFolderDependsOnTheExtractedTopLevel() async throws {
        let root = try temporaryDirectory()
        let sources = root.appendingPathComponent("archives", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        let cases: [(name: String, format: ArchiveFormat, files: [String: String], expected: [String: [String]])] = [
            ("pair.zip", .zip, ["a.txt": "a", "b.txt": "b"], ["pair": ["a.txt", "b.txt"]]),
            ("docs.tar", .tar, ["docs/x.txt": "x"], ["docs": ["x.txt"]]),
            ("bundle.tar.gz", .tarGz, ["content/y.txt": "y"], ["content": ["y.txt"]]),
            // A single top-level item of any kind is extracted as stored, like Finder does.
            ("note.zip", .zip, ["note.txt": "n"], [:])
        ]
        for item in cases {
            let archive = try await makeExtractionArchive(in: sources, named: item.name, format: item.format, files: item.files)
            let destination = root.appendingPathComponent("out-" + item.name, isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            _ = try await SystemArchiveService().extractArchive(archive, to: destination, layout: .ownFolder, progress: nil)
            let expectedTop = item.expected.isEmpty ? item.files.keys.sorted() : item.expected.keys.sorted()
            XCTAssertEqual(try extractionListing(destination), expectedTop, item.name)
            for (folder, names) in item.expected {
                XCTAssertEqual(try extractionListing(destination.appendingPathComponent(folder)), names, item.name)
            }
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("out-note.zip/note.txt"), encoding: .utf8), "n")
        // A single top-level link is extracted as stored too, with its exact target.
        let inputs = root.appendingPathComponent("link-input", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        let link = inputs.appendingPathComponent("only")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing.txt")
        let linkArchive = sources.appendingPathComponent("only.tar")
        _ = try await SystemArchiveService().createArchive([link], format: .tar, destination: linkArchive)
        let linkDestination = root.appendingPathComponent("out-only.tar", isDirectory: true)
        try FileManager.default.createDirectory(at: linkDestination, withIntermediateDirectories: false)
        _ = try await SystemArchiveService().extractArchive(linkArchive, to: linkDestination, layout: .ownFolder, progress: nil)
        XCTAssertEqual(try extractionListing(linkDestination), ["only"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linkDestination.appendingPathComponent("only").path),
                       "missing.txt")
        // Extraction as stored is unchanged.
        let flat = sources.appendingPathComponent("pair.zip")
        let stored = root.appendingPathComponent("stored", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(flat, to: stored, layout: .asStored, progress: nil)
        XCTAssertEqual(try extractionListing(stored), ["a.txt", "b.txt"])
    }

    func testArchiveExtractionOwnFolderCollisionLeavesEverythingUntouched() async throws {
        let root = try temporaryDirectory()
        let archive = try await makeExtractionArchive(in: root, named: "pair.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
        let destination = root.appendingPathComponent("out", isDirectory: true)
        let existing = destination.appendingPathComponent("pair", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
        do {
            _ = try await SystemArchiveService().extractArchive(archive, to: destination, layout: .ownFolder, progress: nil)
            XCTFail("Expected a collision")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("pair"))
        }
        XCTAssertEqual(try extractionListing(destination), ["pair"])
        XCTAssertEqual(try extractionListing(existing), ["keep.txt"])
        XCTAssertEqual(try String(contentsOf: existing.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")

        // A dangling link at the folder's name is a collision too and is never followed.
        try FileManager.default.removeItem(at: existing)
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: existing.path, withDestinationPath: missing.path)
        do {
            _ = try await SystemArchiveService().extractArchive(archive, to: destination, layout: .ownFolder, progress: nil)
            XCTFail("Expected a collision")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("pair"))
        }
        XCTAssertEqual(try extractionListing(destination), ["pair"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: existing.path), missing.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testArchiveExtractionOwnFolderCancellationRollsTheFolderBack() async throws {
        let root = try temporaryDirectory()
        let archive = try await makeExtractionArchive(in: root, named: "pair.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let relay = ExtractionCancelRelay()
        let service = SystemArchiveService(moveItem: { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            if target.lastPathComponent == "pair" {
                relay.published = FileManager.default.fileExists(atPath: target.appendingPathComponent("a.txt").path)
                relay.cancel?()
            }
        })
        let task = Task { try await service.extractArchive(archive, to: destination, layout: .ownFolder, progress: nil) }
        relay.cancel = { task.cancel() }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .cancelled)
        }
        XCTAssertTrue(relay.published, "the folder was published before the rollback")
        XCTAssertEqual(try extractionListing(destination), [])
    }

    func testArchiveExtractionOwnFolderKeepsLinksAndRefusesEscapingOnes() async throws {
        let root = try temporaryDirectory()
        let inputs = root.appendingPathComponent("inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        let file = inputs.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let link = inputs.appendingPathComponent("l")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "a.txt")
        let escape = inputs.appendingPathComponent("e")
        try FileManager.default.createSymbolicLink(atPath: escape.path, withDestinationPath: "../outside")

        let linked = root.appendingPathComponent("linked.zip")
        _ = try await SystemArchiveService().createArchive([file, link], format: .zip, destination: linked)
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(linked, to: destination, layout: .ownFolder, progress: nil)
        let folder = destination.appendingPathComponent("linked")
        XCTAssertEqual(try extractionListing(destination), ["linked"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("l").path), "a.txt")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("l"), encoding: .utf8), "a")

        let escaping = root.appendingPathComponent("escaping.zip")
        _ = try await SystemArchiveService().createArchive([file, escape], format: .zip, destination: escaping)
        let refused = root.appendingPathComponent("refused", isDirectory: true)
        try FileManager.default.createDirectory(at: refused, withIntermediateDirectories: false)
        do {
            _ = try await SystemArchiveService().extractArchive(escaping, to: refused, layout: .ownFolder, progress: nil)
            XCTFail("Expected the escaping link to be refused")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .archiveLinkEscapesDestination("e"))
        }
        XCTAssertEqual(try extractionListing(refused), [])
    }

    func testArchiveExtractionHandlesSevenZipRARTarXZAndJAR() async throws {
        let root = try temporaryDirectory()
        let sources = root.appendingPathComponent("archives", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        let sevenZip = try ArchivePasswordTests.fixture("libarchive-7zip-copy.7z", in: sources)
        let rar = try ArchivePasswordTests.fixture("libarchive-rar5-stored.rar", in: sources)
        let inputs = root.appendingPathComponent("xz-inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        try Data("a".utf8).write(to: inputs.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: inputs.appendingPathComponent("b.txt"))
        let xz = sources.appendingPathComponent("bundle.tar.xz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.environment = ["COPYFILE_DISABLE": "1"]
        process.arguments = ["-c", "--no-xattrs", "--no-mac-metadata", "-J", "-f", xz.path, "-C", inputs.path, "a.txt", "b.txt"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let jar = try await makeExtractionArchive(in: sources, named: "app.jar", format: .zip,
                                                  files: ["META-INF/MANIFEST.MF": "Manifest-Version: 1.0\n", "Main.class": "cafe"])
        // The 7z holds a single file, which is extracted as stored; the others get their own folder.
        let single = root.appendingPathComponent("out-" + sevenZip.lastPathComponent, isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(sevenZip, to: single, layout: .ownFolder, progress: nil)
        XCTAssertEqual(try extractionListing(single), ["file1"])
        let cases: [(URL, String, [String])] = [
            (rar, "libarchive-rar5-stored", ["cebula.txt", "make_uue.tcl", "test.bin"]),
            (xz, "bundle", ["a.txt", "b.txt"]),
            (jar, "app", ["META-INF", "Main.class"])
        ]
        for (archive, folder, names) in cases {
            XCTAssertTrue(ArchiveIndex.isBrowsableExtension(archive), archive.lastPathComponent)
            let destination = root.appendingPathComponent("out-" + archive.lastPathComponent, isDirectory: true)
            _ = try await SystemArchiveService().extractArchive(archive, to: destination, layout: .ownFolder, progress: nil)
            XCTAssertEqual(try extractionListing(destination), [folder], archive.lastPathComponent)
            XCTAssertEqual(try extractionListing(destination.appendingPathComponent(folder)), names, archive.lastPathComponent)
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("out-bundle.tar.xz/bundle/b.txt"), encoding: .utf8), "b")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("out-app.jar/app/Main.class"), encoding: .utf8), "cafe")
    }

    // MARK: Several archives

    func testArchiveExtractionOfSeveralArchivesAsksOnceAndGivesEachItsFolder() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let pair = try await makeExtractionArchive(in: left, named: "pair.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
        let docs = try await makeExtractionArchive(in: left, named: "docs.tar", format: .tar, files: ["docs/x.txt": "x"])
        let sevenZip = try ArchivePasswordTests.fixture("libarchive-7zip-copy.7z", in: left)
        try await selectExtractionEntries([pair, docs, sevenZip], in: model.leftPanel)
        let archives = FileContextMenuEligibility.extractableArchiveURLs(
            for: model.leftPanel.selectedEntries, isRemoteReadOnly: false, isBrowsingArchive: false)
        XCTAssertEqual(archives.count, 3)
        var titles: [String] = []
        AppModel.runPrompt = { alert in titles.append(alert.messageText); return .alertFirstButtonReturn }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel(archives, source: .left, chooseDestination: false, otherPanel: true)
        XCTAssertEqual(model.mutationState?.progress.kind, .archiveExtract)
        XCTAssertEqual(model.mutationState?.progress.total, 3)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 3)])
        // The 7z holds a single file, which is extracted as stored.
        XCTAssertEqual(try extractionListing(right), ["docs", "file1", "pair"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("pair")), ["a.txt", "b.txt"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("docs")), ["x.txt"])
    }

    func testArchiveExtractionCancelKeepsFinishedArchivesAndRollsBackTheCurrentOne() async throws {
        let root = try temporaryDirectory()
        let service = HeldExtractionService(held: "b.zip")
        let (model, left, right) = try await extractionPanels(in: root, archiveService: service)
        var archives: [URL] = []
        for name in ["a", "b", "c"] {
            archives.append(try await makeExtractionArchive(in: left, named: name + ".zip", format: .zip,
                                                            files: [name + "1.txt": name, name + "2.txt": name]))
        }
        try await selectExtractionEntries(archives, in: model.leftPanel)
        var prompts = 0
        AppModel.runPrompt = { _ in prompts += 1; return .alertFirstButtonReturn }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel(archives, source: .left, chooseDestination: false, otherPanel: true)
        let operation = try XCTUnwrap(model.mutationState?.id)
        try await waitUntil("the second archive to be published") { service.isHolding }
        try await waitUntil("progress by archives") { model.mutationState?.progress.completed == 1 }
        XCTAssertEqual(model.mutationState?.id, operation, "one operation for the whole batch")
        XCTAssertEqual(model.mutationState?.progress.total, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("b/b1.txt").path))

        model.cancelMutation()
        try await waitForMutationToFinish(model)

        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(try extractionListing(right), ["a"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("a")), ["a1.txt", "a2.txt"])
        XCTAssertEqual(model.errorMessage, L10n.string("archive.extract.batchCancelled", 1, 3))
    }

    func testArchiveExtractionFailureStopsTheBatchAndNamesTheArchive() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let good = try await makeExtractionArchive(in: left, named: "good.zip", format: .zip, files: ["g.txt": "g", "h.txt": "h"])
        let broken = left.appendingPathComponent("broken.zip")
        try Data("PK\u{3}\u{4} this is not a ZIP archive".utf8).write(to: broken)
        let other = try await makeExtractionArchive(in: left, named: "other.zip", format: .zip, files: ["o.txt": "o", "p.txt": "p"])
        try await selectExtractionEntries([good, broken, other], in: model.leftPanel)
        AppModel.runPrompt = { _ in .alertFirstButtonReturn }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([good, broken, other], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertEqual(try extractionListing(right), ["good"])
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.hasPrefix(L10n.string("archive.extract.batchFailed", 1, 3, "broken.zip", "")), message)
        XCTAssertGreaterThan(message.count, L10n.string("archive.extract.batchFailed", 1, 3, "broken.zip", "").count, message)
    }

    func testArchiveExtractionCollisionCancelStopsTheRestAndOverwritesNothing() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        var archives: [URL] = []
        for name in ["a", "b", "c"] {
            archives.append(try await makeExtractionArchive(in: left, named: name + ".zip", format: .zip,
                                                            files: [name + "1.txt": name, name + "2.txt": name]))
        }
        let existing = right.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
        try await selectExtractionEntries(archives, in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel(archives, source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 3), L10n.string("archive.extract.collisionTitle")])
        XCTAssertEqual(try extractionListing(right), ["a", "b"])
        XCTAssertEqual(try extractionListing(existing), ["keep.txt"])
        XCTAssertEqual(try String(contentsOf: existing.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")
        XCTAssertEqual(model.errorMessage, L10n.string("archive.extract.batchCancelled", 1, 3))
    }

    func testArchiveExtractionAsksForThePasswordOfEachEncryptedArchive() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let fixture = try ArchivePasswordTests.fixture(ArchivePasswordTests.zipCrypto, in: root)
        let one = left.appendingPathComponent("one.zip"), two = left.appendingPathComponent("two.zip")
        try FileManager.default.copyItem(at: fixture, to: one)
        try FileManager.default.copyItem(at: fixture, to: two)
        try await selectExtractionEntries([one, two], in: model.leftPanel)
        var passwordPrompts: [String] = []
        AppModel.runPrompt = { alert in
            if let field = alert.accessoryView as? NSSecureTextField {
                passwordPrompts.append(alert.informativeText)
                field.stringValue = ArchivePasswordTests.zipCryptoPassword
            }
            return .alertFirstButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([one, two], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(passwordPrompts, [L10n.string("archive.password.message", "one.zip"),
                                         L10n.string("archive.password.message", "two.zip")])
        XCTAssertEqual(try extractionListing(right), ["one", "two"])
        for folder in ["one", "two"] {
            for (file, hash) in ArchivePasswordTests.zipCryptoHashes {
                XCTAssertEqual(try ArchivePasswordTests.sha256(right.appendingPathComponent(folder + "/" + file)), hash)
            }
        }
    }

    func testArchiveExtractionChecksEachArchiveAgainstItsStateAtStart() async throws {
        let root = try temporaryDirectory()
        let service = HeldExtractionService(held: "a.zip")
        let (model, left, right) = try await extractionPanels(in: root, archiveService: service)
        let first = try await makeExtractionArchive(in: left, named: "a.zip", format: .zip, files: ["a1.txt": "a", "a2.txt": "a"])
        let second = try await makeExtractionArchive(in: left, named: "b.zip", format: .zip, files: ["b1.txt": "b", "b2.txt": "b"])
        try await selectExtractionEntries([first, second], in: model.leftPanel)
        AppModel.runPrompt = { _ in .alertFirstButtonReturn }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([first, second], source: .left, chooseDestination: false, otherPanel: true)
        try await waitUntil("the first archive to be published") { service.isHolding }
        let handle = try FileHandle(forWritingTo: second)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        service.release()
        try await waitForMutationToFinish(model)

        XCTAssertEqual(try extractionListing(right), ["a"])
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertEqual(message, L10n.string("archive.extract.batchFailed", 1, 2, "b.zip", ArchiveBrowserError.sourceChanged.localizedDescription))
    }

    // MARK: Batch own-folder collisions (#223)

    func testArchiveExtractionBatchWithSameStemNamesCreatesUniqueFolders() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let zip = try await makeExtractionArchive(
            in: left, named: "foo.zip", format: .zip,
            files: ["zip1.txt": "from-zip-1", "zip2.txt": "from-zip-2"]
        )
        let tar = try await makeExtractionArchive(
            in: left, named: "foo.tar", format: .tar,
            files: ["tar1.txt": "from-tar-1", "tar2.txt": "from-tar-2"]
        )
        try await selectExtractionEntries([zip, tar], in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2)])
        XCTAssertEqual(try extractionListing(right), ["foo", "foo 2"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo")), ["zip1.txt", "zip2.txt"])
        XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("foo/zip1.txt"), encoding: .utf8), "from-zip-1")
        XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("foo/zip2.txt"), encoding: .utf8), "from-zip-2")
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo 2")), ["tar1.txt", "tar2.txt"])
        XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("foo 2/tar1.txt"), encoding: .utf8), "from-tar-1")
        XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("foo 2/tar2.txt"), encoding: .utf8), "from-tar-2")
    }

    func testArchiveExtractionBatchPreExistingFolderFileOrLinkShowsCollisionDialog() async throws {
        // Pre-existing folder named "foo" must trigger the collision dialog and stay untouched.
        do {
            let root = try temporaryDirectory()
            let (model, left, right) = try await extractionPanels(in: root)
            let zip = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
            let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["c.txt": "c", "d.txt": "d"])
            let existing = right.appendingPathComponent("foo", isDirectory: true)
            try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
            try await selectExtractionEntries([zip, tar], in: model.leftPanel)
            var titles: [String] = []
            AppModel.runPrompt = { alert in
                titles.append(alert.messageText)
                return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            }
            addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

            model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
            try await waitForMutationToFinish(model)

            XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2), L10n.string("archive.extract.collisionTitle")])
            XCTAssertEqual(try extractionListing(right), ["foo"])
            XCTAssertEqual(try extractionListing(existing), ["keep.txt"])
            XCTAssertEqual(try String(contentsOf: existing.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")
        }

        // Pre-existing regular file named "foo" must trigger the collision dialog and stay untouched.
        do {
            let root = try temporaryDirectory()
            let (model, left, right) = try await extractionPanels(in: root)
            let zip = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
            let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["c.txt": "c", "d.txt": "d"])
            let existingFile = right.appendingPathComponent("foo")
            try Data("existing-file".utf8).write(to: existingFile)
            try await selectExtractionEntries([zip, tar], in: model.leftPanel)
            var titles: [String] = []
            AppModel.runPrompt = { alert in
                titles.append(alert.messageText)
                return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            }
            addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

            model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
            try await waitForMutationToFinish(model)

            XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2), L10n.string("archive.extract.collisionTitle")])
            XCTAssertEqual(try extractionListing(right), ["foo"])
            XCTAssertEqual(try String(contentsOf: existingFile, encoding: .utf8), "existing-file")
        }

        // Pre-existing dangling symbolic link named "foo" must trigger the collision dialog and never be followed.
        do {
            let root = try temporaryDirectory()
            let (model, left, right) = try await extractionPanels(in: root)
            let zip = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
            let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["c.txt": "c", "d.txt": "d"])
            let missing = root.appendingPathComponent("missing-target", isDirectory: true)
            let existingLink = right.appendingPathComponent("foo")
            try FileManager.default.createSymbolicLink(atPath: existingLink.path, withDestinationPath: missing.path)
            try await selectExtractionEntries([zip, tar], in: model.leftPanel)
            var titles: [String] = []
            AppModel.runPrompt = { alert in
                titles.append(alert.messageText)
                return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            }
            addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

            model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
            try await waitForMutationToFinish(model)

            XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2), L10n.string("archive.extract.collisionTitle")])
            XCTAssertEqual(try extractionListing(right), ["foo"])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: existingLink.path), missing.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        }
    }

    func testArchiveExtractionBatchSkipsPreExistingNumberedNamesIncludingDanglingLinks() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let zip = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a1.txt": "1", "a2.txt": "2"])
        let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["b1.txt": "3", "b2.txt": "4"])
        let tarGz = try await makeExtractionArchive(in: left, named: "foo.tar.gz", format: .tarGz, files: ["c1.txt": "5", "c2.txt": "6"])
        let existingTwo = right.appendingPathComponent("foo 2", isDirectory: true)
        try FileManager.default.createDirectory(at: existingTwo, withIntermediateDirectories: false)
        try Data("preexisting-2".utf8).write(to: existingTwo.appendingPathComponent("keep.txt"))
        let existingFourLink = right.appendingPathComponent("foo 4")
        let missingTarget = root.appendingPathComponent("nowhere")
        try FileManager.default.createSymbolicLink(atPath: existingFourLink.path, withDestinationPath: missingTarget.path)
        try await selectExtractionEntries([zip, tar, tarGz], in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([zip, tar, tarGz], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 3)])
        XCTAssertEqual(try extractionListing(right), ["foo", "foo 2", "foo 3", "foo 4", "foo 5"])
        XCTAssertEqual(try extractionListing(existingTwo), ["keep.txt"])
        XCTAssertEqual(try String(contentsOf: existingTwo.appendingPathComponent("keep.txt"), encoding: .utf8), "preexisting-2")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: existingFourLink.path), missingTarget.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo")), ["a1.txt", "a2.txt"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo 3")), ["b1.txt", "b2.txt"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo 5")), ["c1.txt", "c2.txt"])
    }

    func testArchiveExtractionBatchSingleTopLevelItemRules() async throws {
        // 1. A single-top-level-folder archive ("foo/") creates "foo" without its own folder,
        //    a single-top-level-file archive extracts as stored without its own folder,
        //    and a later multi-item "foo.tar" gets "foo 2".
        do {
            let root = try temporaryDirectory()
            let (model, left, right) = try await extractionPanels(in: root)
            let singleFolder = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["foo/only.txt": "single-dir"])
            let singleFile = try await makeExtractionArchive(in: left, named: "note.zip", format: .zip, files: ["note.txt": "just-note"])
            let multiItem = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["x.txt": "x", "y.txt": "y"])
            try await selectExtractionEntries([singleFolder, singleFile, multiItem], in: model.leftPanel)
            var titles: [String] = []
            AppModel.runPrompt = { alert in
                titles.append(alert.messageText)
                return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            }
            addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

            model.extractArchivesFromPanel([singleFolder, singleFile, multiItem], source: .left, chooseDestination: false, otherPanel: true)
            try await waitForMutationToFinish(model)

            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 3)])
            XCTAssertEqual(try extractionListing(right), ["foo", "foo 2", "note.txt"])
            XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("foo/only.txt"), encoding: .utf8), "single-dir")
            XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("note.txt"), encoding: .utf8), "just-note")
            XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo 2")), ["x.txt", "y.txt"])
        }

        // 2. A single-top-level-item archive is NEVER renamed when its stored item collides
        //    with a folder created earlier in the same batch; the collision dialog appears instead.
        do {
            let root = try temporaryDirectory()
            let (model, left, right) = try await extractionPanels(in: root)
            let multiItem = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a.txt": "a", "b.txt": "b"])
            let collidingSingle = try await makeExtractionArchive(in: left, named: "other.tar", format: .tar, files: ["foo/inside.txt": "inside"])
            try await selectExtractionEntries([multiItem, collidingSingle], in: model.leftPanel)
            var titles: [String] = []
            AppModel.runPrompt = { alert in
                titles.append(alert.messageText)
                return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
            }
            addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

            model.extractArchivesFromPanel([multiItem, collidingSingle], source: .left, chooseDestination: false, otherPanel: true)
            try await waitForMutationToFinish(model)

            XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2), L10n.string("archive.extract.collisionTitle")])
            XCTAssertEqual(try extractionListing(right), ["foo"])
            XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo")), ["a.txt", "b.txt"])
        }
    }

    func testArchiveExtractionCancelledArchiveLeavesNothingBlockingLaterBatchAndSeparateBatchCollides() async throws {
        let root = try temporaryDirectory()
        let service = HeldExtractionService(held: "foo.zip")
        let (model, left, right) = try await extractionPanels(in: root, archiveService: service)
        let zip = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["z1.txt": "z1", "z2.txt": "z2"])
        let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["t1.txt": "t1", "t2.txt": "t2"])
        try await selectExtractionEntries([zip, tar], in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return alert.messageText == L10n.string("archive.extract.collisionTitle")
                ? .alertSecondButtonReturn : .alertFirstButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        // First batch: cancel while foo.zip is held after publication; rollback must leave nothing behind.
        model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
        try await waitUntil("foo.zip to be held after publication") { service.isHolding }
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("foo/z1.txt").path))
        model.cancelMutation()
        try await waitForMutationToFinish(model)
        XCTAssertEqual(try extractionListing(right), [])

        // Release the service and run a fresh batch of foo.zip + foo.tar: must create foo and foo 2 cleanly.
        service.release()
        titles.removeAll()
        model.extractArchivesFromPanel([zip, tar], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 2)])
        XCTAssertEqual(try extractionListing(right), ["foo", "foo 2"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo")), ["z1.txt", "z2.txt"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo 2")), ["t1.txt", "t2.txt"])

        // A second, separate batch extracting foo.zip into the same destination must treat "foo" as pre-existing -> collision dialog.
        titles.removeAll()
        try await selectExtractionEntries([zip], in: model.leftPanel)
        model.extractArchiveFromPanel(zip, source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitle"), L10n.string("archive.extract.collisionTitle")])
        XCTAssertEqual(try extractionListing(right), ["foo", "foo 2"])
    }

    func testArchiveExtractionFailedArchiveLeavesNothingBlockingOrRenamingLaterArchive() async throws {
        let root = try temporaryDirectory()
        let (model, left, right) = try await extractionPanels(in: root)
        let broken = left.appendingPathComponent("foo.zip")
        try Data("PK\u{3}\u{4} corrupt archive bytes".utf8).write(to: broken)
        let tar = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["t1.txt": "t1", "t2.txt": "t2"])
        try await selectExtractionEntries([broken, tar], in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return alert.messageText == L10n.string("archive.extract.collisionTitle")
                ? .alertSecondButtonReturn : .alertFirstButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        // First batch fails on broken foo.zip and must leave no folder or staging behind.
        model.extractArchivesFromPanel([broken, tar], source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try extractionListing(right), [])

        // Extracting foo.tar afterwards must create "foo" (not "foo 2" and no collision dialog).
        model.presentError(nil)
        titles.removeAll()
        try await selectExtractionEntries([tar], in: model.leftPanel)
        model.extractArchiveFromPanel(tar, source: .left, chooseDestination: false, otherPanel: true)
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitle")])
        XCTAssertEqual(try extractionListing(right), ["foo"])
        XCTAssertEqual(try extractionListing(right.appendingPathComponent("foo")), ["t1.txt", "t2.txt"])
    }

    func testArchiveExtractionBatchRecordsAreKeyedByFullDestinationPath() async throws {
        let root = try temporaryDirectory()
        let zip = try await makeExtractionArchive(in: root, named: "foo.zip", format: .zip, files: ["a1.txt": "a1", "a2.txt": "a2"])
        let tar = try await makeExtractionArchive(in: root, named: "foo.tar", format: .tar, files: ["b1.txt": "b1", "b2.txt": "b2"])
        let destA = root.appendingPathComponent("destA", isDirectory: true)
        let destB = root.appendingPathComponent("destB", isDirectory: true)
        try FileManager.default.createDirectory(at: destA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destB.appendingPathComponent("foo", isDirectory: true), withIntermediateDirectories: true)
        try Data("preexisting-b".utf8).write(to: destB.appendingPathComponent("foo/keep.txt"))

        let service = SystemArchiveService()
        let first = try await service.extractArchive(zip, to: destA, layout: .ownFolder, progress: nil)
        XCTAssertEqual(first.createdFolders.count, 1)

        // Batch record for destA/foo must NOT cause destB/foo to be renamed.
        do {
            _ = try await service.extractArchive(tar, to: destB, layout: .ownFolderInBatch(first.createdFolders), progress: nil)
            XCTFail("Expected collision in destB")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("foo"))
        }
        XCTAssertEqual(try extractionListing(destB), ["foo"])
        XCTAssertEqual(try String(contentsOf: destB.appendingPathComponent("foo/keep.txt"), encoding: .utf8), "preexisting-b")

        // Same batch record DOES allow renaming in destA.
        let second = try await service.extractArchive(tar, to: destA, layout: .ownFolderInBatch(first.createdFolders), progress: nil)
        XCTAssertEqual(second.createdFolders.count, 1)
        XCTAssertEqual(try extractionListing(destA), ["foo", "foo 2"])
    }

    func testArchiveExtractionBatchReplacedFolderIdentityMismatchShowsCollisionDialog() async throws {
        let root = try temporaryDirectory()
        let service = HeldExtractionService(held: "mid.zip")
        let (model, left, right) = try await extractionPanels(in: root, archiveService: service)
        let first = try await makeExtractionArchive(in: left, named: "foo.zip", format: .zip, files: ["a1.txt": "a1", "a2.txt": "a2"])
        let middle = try await makeExtractionArchive(in: left, named: "mid.zip", format: .zip, files: ["m1.txt": "m1", "m2.txt": "m2"])
        let second = try await makeExtractionArchive(in: left, named: "foo.tar", format: .tar, files: ["b1.txt": "b1", "b2.txt": "b2"])
        try await selectExtractionEntries([first, middle, second], in: model.leftPanel)
        var titles: [String] = []
        AppModel.runPrompt = { alert in
            titles.append(alert.messageText)
            return titles.count == 1 ? .alertFirstButtonReturn : .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.extractArchivesFromPanel([first, middle, second], source: .left, chooseDestination: false, otherPanel: true)
        try await waitUntil("mid.zip to be held after foo.zip completed") { service.isHolding }

        // Replace the batch-created "foo" folder with a brand-new folder at the same path (different identity).
        let fooURL = right.appendingPathComponent("foo", isDirectory: true)
        try FileManager.default.removeItem(at: fooURL)
        try FileManager.default.createDirectory(at: fooURL, withIntermediateDirectories: false)
        try Data("external".utf8).write(to: fooURL.appendingPathComponent("external.txt"))

        service.release()
        try await waitForMutationToFinish(model)

        XCTAssertEqual(titles, [L10n.string("archive.extract.confirmTitleMany", 3), L10n.string("archive.extract.collisionTitle")])
        XCTAssertEqual(try extractionListing(right), ["foo", "mid"])
        XCTAssertEqual(try extractionListing(fooURL), ["external.txt"])
        XCTAssertEqual(try String(contentsOf: fooURL.appendingPathComponent("external.txt"), encoding: .utf8), "external")
    }

    func testArchiveExtractionBatchIntoSymlinkedDestinationCreatesUniqueFolders() async throws {
        let root = try temporaryDirectory()
        let archives = root.appendingPathComponent("archives", isDirectory: true)
        try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: false)
        let zip = try await makeExtractionArchive(in: archives, named: "foo.zip", format: .zip, files: ["a1.txt": "a1", "a2.txt": "a2"])
        let tar = try await makeExtractionArchive(in: archives, named: "foo.tar", format: .tar, files: ["b1.txt": "b1", "b2.txt": "b2"])
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: destination.path)
        let model = AppModel(previewService: InertPreviewService(), archiveService: SystemArchiveService(),
                             userDefaults: isolatedSessionDefaults())
        failOnPrompt()

        model.startExtractArchives([zip, tar], destination: alias)
        try await waitForMutationToFinish(model)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try extractionListing(destination), ["foo", "foo 2"])
        XCTAssertEqual(try extractionListing(destination.appendingPathComponent("foo")), ["a1.txt", "a2.txt"])
        XCTAssertEqual(try extractionListing(destination.appendingPathComponent("foo 2")), ["b1.txt", "b2.txt"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), destination.path)
    }

    func testArchivePanelRowsShowStoredDatesAndSortByThem() async throws {
        let root = try temporaryDirectory()
        let older = Date(timeIntervalSince1970: 1_600_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_000_002)
        let inputs = root.appendingPathComponent("dated", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        let first = inputs.appendingPathComponent("a-newer.txt")
        let second = inputs.appendingPathComponent("b-older.txt")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: first.path)
        try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: second.path)
        for (name, format) in [("dated.zip", ArchiveFormat.zip), ("dated.tar", .tar)] {
            let archive = root.appendingPathComponent(name)
            _ = try await SystemArchiveService().createArchive([first, second], format: format, destination: archive)
            let index = try ArchiveIndex.open(archive)
            let rows = try index.items(in: "").map { ArchivePanelTableRow.archive($0) }
            let dates = Dictionary(uniqueKeysWithValues: rows.map { ($0.entry.name, $0.entry.modified) })
            XCTAssertEqual(dates["a-newer.txt"] ?? nil, newer, name)
            XCTAssertEqual(dates["b-older.txt"] ?? nil, older, name)
            let byDate = FileEntrySorting.sorted(rows.map(\.entry), by: FileSortOrder(key: .modified, ascending: true))
            XCTAssertEqual(byDate.map(\.name), ["b-older.txt", "a-newer.txt"], name)
            let byDateDescending = FileEntrySorting.sorted(rows.map(\.entry), by: FileSortOrder(key: .modified, ascending: false))
            XCTAssertEqual(byDateDescending.map(\.name), ["a-newer.txt", "b-older.txt"], name)
        }
    }

    // MARK: Helpers

    /// An archive of `files` (name: text), written by the app's own writer.
    func makeExtractionArchive(in folder: URL, named name: String, format: ArchiveFormat,
                               files: [String: String]) async throws -> URL {
        let inputs = folder.deletingLastPathComponent()
            .appendingPathComponent("inputs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: inputs) }
        var sources: [URL] = []
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let source = inputs.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: source)
            let top = inputs.appendingPathComponent(String(path.split(separator: "/")[0]))
            if !sources.contains(top) { sources.append(top) }
        }
        let archive = folder.appendingPathComponent(name)
        _ = try await SystemArchiveService().createArchive(sources, format: format, destination: archive)
        return archive
    }

    /// Every name in the folder, hidden staging folders included.
    func extractionListing(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    /// A model whose left panel shows `left` and right panel shows `right`, both new and empty.
    func extractionPanels(in root: URL, archiveService: any ArchiveService = SystemArchiveService())
        async throws -> (AppModel, URL, URL) {
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        return (model, left.standardizedFileURL, right.standardizedFileURL)
    }

    func selectExtractionEntries(_ urls: [URL], in panel: PanelModel) async throws {
        panel.load()
        try await waitForPanel(panel)
        let names = Set(urls.map(\.lastPathComponent))
        panel.selection = Set(panel.entries.filter { names.contains($0.name) }.map(\.id))
        XCTAssertEqual(panel.selectedEntries.count, urls.count)
    }
}

private final class ExtractionCancelRelay: @unchecked Sendable {
    var cancel: (() -> Void)?
    var published = false
}

/// Extracts with the real service. The archive named `held` waits after its first item is published,
/// until `release()` or Cancel, so the batch can be inspected and cancelled at that point.
private final class HeldExtractionService: ArchiveService, @unchecked Sendable {
    private let held: String
    private let lock = NSLock()
    private var holding = false
    private var released = false
    var isHolding: Bool { lock.withLock { holding } }

    init(held: String) { self.held = held }

    func release() { lock.withLock { released = true } }

    func createArchive(_ sources: [URL], format: ArchiveFormat, level: ArchiveCompressionLevel, destination: URL,
                       progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await SystemArchiveService().createArchive(sources, format: format, level: level, destination: destination, progress: progress)
    }

    func extractArchive(_ archive: URL, to destination: URL, progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await extractArchive(archive, to: destination, layout: .asStored, progress: progress)
    }

    func extractArchive(_ archive: URL, to destination: URL, layout: ArchiveExtractionLayout,
                        progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        guard archive.lastPathComponent == held else {
            return try await SystemArchiveService().extractArchive(archive, to: destination, layout: layout, progress: progress)
        }
        let service = SystemArchiveService(moveItem: { [self] source, target in
            try FileManager.default.moveItem(at: source, to: target)
            lock.withLock { holding = true }
            while !Task.isCancelled && !lock.withLock({ released }) { usleep(5_000) }
        })
        return try await service.extractArchive(archive, to: destination, layout: layout, progress: progress)
    }
}
