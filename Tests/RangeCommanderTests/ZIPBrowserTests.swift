import Foundation
import Darwin
import XCTest
import ZIPFoundation
@testable import RangeCommander

final class ZIPBrowserTests: XCTestCase {
    private var artifacts: [URL] = []

    override func tearDown() {
        for artifact in artifacts { try? FileManager.default.removeItem(at: artifact) }
        artifacts.removeAll()
        super.tearDown()
    }

    func testIndexesNestedUnicodeAndNewlineNamesWithoutLineParsing() throws {
        let archive = try makeArchive([
            ("folder/", .directory, Data()),
            ("folder/café.txt", .file, Data("one".utf8)),
            ("folder/line\nbreak.txt", .file, Data("two".utf8))
        ])
        let index = try ArchiveIndex.open(archive)

        let root = try index.items(in: "")
        XCTAssertEqual(root.map(\.name), ["folder"])
        let nested = try index.items(in: key("folder"))
        XCTAssertEqual(Set(nested.map(\.name)), Set(["café.txt", "line\nbreak.txt"]))
        XCTAssertEqual(nested.first(where: { $0.name == "café.txt" })?.size, 3)
    }

    func testRejectsUnsafeAndDuplicateNormalizedPaths() throws {
        for path in ["../escape.txt", "/absolute.txt", "C:/absolute.txt", "folder//file", "folder/./file", "folder/../escape", "folder\\file"] {
            let archive = try makeArchive([(path, .file, Data())])
            XCTAssertThrowsError(try ArchiveIndex.open(archive), "Expected rejection for \(path)")
        }

        let archive = try makeArchive([
            ("café.txt", .file, Data("first".utf8)),
            ("cafe\u{301}.txt", .file, Data("second".utf8))
        ])
        XCTAssertThrowsError(try ArchiveIndex.open(archive)) { error in
            guard case ArchiveBrowserError.duplicateEntry = error else {
                return XCTFail("Expected normalized duplicate, received \(error)")
            }
        }
    }

    /// Since #195 a ZIP link is an inert row, as in a TAR; an archive URL that is a link is still refused.
    func testSymlinkEntriesAreInertRowsAndSymlinkArchiveURLsAreRejected() throws {
        let archive = try makeArchive([("link", .symlink, Data("target".utf8))])
        let items = try ArchiveIndex.open(archive).items(in: "")
        XCTAssertEqual(items.map(\.kind), [.link])
        XCTAssertEqual(items.map(\.name), ["link"])

        let ordinaryArchive = try makeArchive([("note.txt", .file, Data())])
        let link = try temporaryDirectory().appendingPathComponent("archive-link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: ordinaryArchive)
        XCTAssertFalse(ArchiveIndex.canIndexAny(link))
        XCTAssertThrowsError(try ArchiveIndex.open(link))
    }

    func testRejectsInvalidArchiveAndDetectsArchiveReplacement() throws {
        let root = try temporaryDirectory()
        let broken = root.appendingPathComponent("broken.zip")
        try Data("not a zip".utf8).write(to: broken)
        XCTAssertThrowsError(try ArchiveIndex.open(broken))

        let archive = try makeArchive([("old.txt", .file, Data())])
        let index = try ArchiveIndex.open(archive)
        let replacement = try makeArchive([("new.txt", .file, Data())])
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.moveItem(at: replacement, to: archive)
        XCTAssertThrowsError(try index.items(in: "")) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .sourceChanged)
        }
    }

    func testEntryDepthLengthAndCountLimits() throws {
        let deepPath = Array(repeating: "d", count: ArchiveIndex.maximumDepth + 1).joined(separator: "/") + "/item"
        XCTAssertThrowsError(try ArchiveIndex.open(makeArchive([(deepPath, .file, Data())]))) { error in
            guard case ArchiveBrowserError.pathTooDeep = error else {
                return XCTFail("Expected depth limit, received \(error)")
            }
        }
        let longPath = String(repeating: "x", count: ArchiveIndex.maximumPathScalars + 1)
        XCTAssertThrowsError(try ArchiveIndex.open(makeArchive([(longPath, .file, Data())])))

        let manyEntries = (0...4).map { ("item-\($0)", Entry.EntryType.file, Data()) }
        XCTAssertThrowsError(try ArchiveIndex.open(makeArchive(manyEntries), entryLimit: 4)) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .tooManyEntries)
        }
    }

    @MainActor
    func testSelectiveCopyStreamsSelectedFilesToDestinationAndUndoRemovesOnlyOriginals() async throws {
        let destination = try temporaryDirectory()
        let unrelated = destination.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        let archive = try makeArchive([
            ("folder/first.txt", .file, Data("first payload".utf8)),
            ("folder/second.txt", .file, Data("second payload".utf8)),
            ("other/ignored.txt", .file, Data("ignored".utf8))
        ])
        let index = try ArchiveIndex.open(archive)
        let selected = try index.items(in: key("folder"))

        let history = try await ArchiveSelectionTestSupport.extract(selected, of: index, to: destination)
        // The selection keeps its archive path, so `folder` is created and nothing else.
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/first.txt")), Data("first payload".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/second.txt")), Data("second payload".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: destination.path)), ["folder", "keep.txt"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("folder").path)),
                       ["first.txt", "second.txt"])
        for name in ["first.txt", "second.txt"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.appendingPathComponent("folder/" + name).path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o644)
        }

        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
    }

    @MainActor
    func testSelectiveCopyCollisionAndDestinationReplacementFailBeforePublish() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([
            ("one.txt", .file, Data("one".utf8)),
            ("two.txt", .file, Data("two".utf8))
        ])
        let index = try ArchiveIndex.open(archive)
        let plan = try ArchiveSelectionTestSupport.plan(index.items(in: ""), of: index, to: destination)
        try Data("pre-existing".utf8).write(to: destination.appendingPathComponent("two.txt"))
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("Expected a collision")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("two.txt"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("one.txt").path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("two.txt")), Data("pre-existing".utf8))
        XCTAssertFalse(history.canUndo)

        let symlinkDestination = try temporaryDirectory()
        let sentinel = symlinkDestination.appendingPathComponent("sentinel.txt")
        try Data("sentinel".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: symlinkDestination.appendingPathComponent("one.txt"),
            withDestinationURL: sentinel
        )
        XCTAssertThrowsError(try ArchiveSelectionTestSupport.plan(index.items(in: ""), of: index, to: symlinkDestination)) { error in
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("one.txt"), "The symlink must block extraction")
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("sentinel".utf8))

        let replacedDestination = try temporaryDirectory()
        let changedPlan = try ArchiveSelectionTestSupport.plan(index.items(in: ""), of: index, to: replacedDestination)
        let movedAside = replacedDestination.deletingLastPathComponent()
            .appendingPathComponent("moved-\(UUID().uuidString)", isDirectory: true)
        artifacts.append(movedAside)
        try FileManager.default.moveItem(at: replacedDestination, to: movedAside)
        try FileManager.default.createDirectory(at: replacedDestination, withIntermediateDirectories: false)
        do {
            try await changedPlan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("A replaced destination must be refused")
        } catch {
            XCTAssertEqual(error as? ArchiveBrowserError, .destinationChanged)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: replacedDestination.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: movedAside.path), [])
        XCTAssertFalse(history.canUndo)
    }

    @MainActor
    func testSelectiveCopyRejectsChangedArchiveAndOversizedPlan() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("note.txt", .file, Data("note".utf8))])
        let index = try ArchiveIndex.open(archive)
        let plan = try ArchiveSelectionTestSupport.plan(index.items(in: ""), of: index, to: destination)
        let replacement = try makeArchive([("new.txt", .file, Data("new".utf8))])
        try FileManager.default.removeItem(at: archive)
        try FileManager.default.moveItem(at: replacement, to: archive)
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("A changed archive must be refused")
        } catch {
            XCTAssertEqual(error as? ArchiveBrowserError, .sourceChanged)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertFalse(history.canUndo)

        let small = try makeArchive([("large", .file, Data())])
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: small, paths: ["large"], destination: destination,
                                                                sizes: [ArchiveCopyService.maximumFileBytes + 1])) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .expandedDataLimit)
        }
        let batch = (0..<3).map { "file-\($0)" }
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: small, paths: batch, destination: destination,
                                                                sizes: Array(repeating: ArchiveIndex.maximumExpandedBytes / 2, count: 3))) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .expandedDataLimit)
        }
        let tooManyFiles = (0...ArchiveCopyService.maximumFiles).map { "file-\($0)" }
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: small, paths: tooManyFiles, destination: destination)) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .copySelection)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testIndexRejectsChecksumMismatchBeforeCopyCanPublishOutput() throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("bad-crc.txt", .file, Data("verified payload".utf8))])
        var bytes = [UInt8](try Data(contentsOf: archive))
        let centralSignature: [UInt8] = [0x50, 0x4b, 0x01, 0x02]
        let centralOffset = try XCTUnwrap((0..<(bytes.count - 4)).first { Array(bytes[$0..<$0 + 4]) == centralSignature })
        bytes[centralOffset + 16] ^= 0xff // Corrupt only the checksum stored in the central directory.
        try Data(bytes).write(to: archive)

        XCTAssertThrowsError(try ArchiveIndex.open(archive)) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .invalidArchive)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    @MainActor
    func testUndoRefusesToRemoveEditedCopyOutFile() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("note.txt", .file, Data("original".utf8))])
        let index = try ArchiveIndex.open(archive)
        let history = try await ArchiveSelectionTestSupport.extract(index.items(in: ""), of: index, to: destination)
        try Data("user edit".utf8).write(to: destination.appendingPathComponent("note.txt"))

        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("note.txt")), Data("user edit".utf8))
        XCTAssertTrue(history.canUndo)
    }

    @MainActor
    func testUndoRefusesReplacementWithFIFOWithoutBlocking() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("note.txt", .file, Data("original".utf8))])
        let index = try ArchiveIndex.open(archive)
        let history = try await ArchiveSelectionTestSupport.extract(index.items(in: ""), of: index, to: destination)
        let output = destination.appendingPathComponent("note.txt")
        try FileManager.default.removeItem(at: output)
        let result = output.path.withCString { mkfifo($0, 0o600) }
        XCTAssertEqual(result, 0)

        XCTAssertThrowsError(try history.undo())
        var info = stat()
        XCTAssertEqual(output.path.withCString { lstat($0, &info) }, 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO)
    }

    @MainActor
    func testSelectiveCopyCancellationAfterStagingLeavesDestinationUnchanged() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([
            ("one.txt", .file, Data("one".utf8)),
            ("two.txt", .file, Data("two".utf8))
        ])
        let index = try ArchiveIndex.open(archive)
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        // The first update comes from staging, the first finished item from publication.
        for duringStaging in [true, false] {
            let history = OperationHistory()
            do {
                try await ArchiveSelectionTestSupport.extract(index.items(in: ""), of: index, to: destination, history: history,
                                                              progress: { update in
                    if duringStaging || update.completed > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                })
                XCTFail("Expected cancellation before any destination file was kept")
            } catch {
                XCTAssertTrue(ArchiveSelectionTestSupport.isCleanCancellation(error), "\(error)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
            XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
            XCTAssertFalse(history.canUndo)
        }
    }

    @MainActor
    func testAppModelOpensSelectedZIPInsideActivePanelAndFinishesLoading() async throws {
        let root = try temporaryDirectory()
        let archive = try makeArchive([("nested/note.txt", .file, Data("note".utf8))])
        let placedArchive = root.appendingPathComponent("sample.zip")
        try FileManager.default.moveItem(at: archive, to: placedArchive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [placedArchive.path]
        let leftDirectory = model.leftPanel.directory
        let rightDirectory = model.rightPanel.directory
        try await waitForPanel(model.rightPanel)

        model.open(try FileEntry(url: placedArchive))
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        XCTAssertEqual(model.leftPanel.directory, leftDirectory)
        XCTAssertEqual(model.rightPanel.directory, rightDirectory)
        for _ in 0..<1_000 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading, "Opening an archive in a panel must finish loading")
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(browser.items.map(\.name), ["nested"])
    }

    @MainActor
    func testAppModelCopyOutUsesOppositePanelAndRecordsOneUndo() async throws {
        let root = try temporaryDirectory()
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("folder/note.txt", .file, Data("archive data".utf8))])
        let placedArchive = root.appendingPathComponent("sample.zip")
        try FileManager.default.moveItem(at: archive, to: placedArchive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [placedArchive.path]
        let leftPath = model.leftPanel.directory
        let rightPath = model.rightPanel.directory
        model.open(try FileEntry(url: placedArchive))
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        try await waitUntilLoaded(browser)
        browser.open(try XCTUnwrap(browser.items.first(where: { $0.name == "folder" })))

        model.leftPanel.archiveSelection = [try XCTUnwrap(browser.items.first { $0.name == "note.txt" }).path]
        let plan = try model.prepareArchiveSelectionExtraction()
        XCTAssertTrue(try FileObjectIdentity.capture(at: destination).matches(at: plan.destination))
        XCTAssertEqual(plan.paths, ["folder/note.txt"])
        model.confirmArchiveSelectionExtraction(plan)
        for _ in 0..<1_000 {
            if model.mutationState == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(model.mutationState)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/note.txt")), Data("archive data".utf8))
        XCTAssertEqual(model.leftPanel.directory, leftPath)
        XCTAssertEqual(model.rightPanel.directory, rightPath)
        XCTAssertTrue(model.history.canUndo)
        XCTAssertEqual(model.history.items.count, 1)
        XCTAssertNil(model.errorMessage, "Successful extraction must not raise an error")

        model.undo()
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder/note.txt").path))
        XCTAssertFalse(model.history.canUndo)
        model.leftPanel.leaveArchive()
    }

    @MainActor
    func testAppModelRejectsLateCopyCollisionAndKeepsZIPPanelOpen() async throws {
        let root = try temporaryDirectory()
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("folder/note.txt", .file, Data("archive data".utf8))])
        let placedArchive = root.appendingPathComponent("sample.zip")
        try FileManager.default.moveItem(at: archive, to: placedArchive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [placedArchive.path]
        model.open(try FileEntry(url: placedArchive))
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        try await waitUntilLoaded(browser)
        browser.open(try XCTUnwrap(browser.items.first(where: { $0.name == "folder" })))

        model.leftPanel.archiveSelection = [try XCTUnwrap(browser.items.first { $0.name == "note.txt" }).path]
        let plan = try model.prepareArchiveSelectionExtraction()
        let racedDirectory = destination.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: racedDirectory, withIntermediateDirectories: false)
        let racedFile = racedDirectory.appendingPathComponent("note.txt")
        try Data("concurrent file".utf8).write(to: racedFile)
        model.confirmArchiveSelectionExtraction(plan)
        for _ in 0..<1_000 {
            if model.mutationState == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNil(model.mutationState)
        XCTAssertEqual(model.errorMessage, ArchiveServiceError.destinationCollision("folder").localizedDescription)
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(try Data(contentsOf: racedFile), Data("concurrent file".utf8))
        XCTAssertNotNil(model.leftPanel.archiveBrowser, "The archive panel remains open for recovery")
        model.leftPanel.leaveArchive()
    }

    /// #243: an extraction row names the archive, the item (or how many) and the destination
    /// folder; the full paths stay in the detail for its help text and Copy full paths.
    @MainActor
    func testSelectionExtractionRowNamesArchiveItemAndDestinationFolder() async throws {
        let root = try temporaryDirectory()
        let destination = try temporaryDirectory()
        let archive = try makeArchive([
            ("folder/note.txt", .file, Data("note".utf8)),
            ("standalone.txt", .file, Data("standalone".utf8))
        ])
        let placedArchive = root.appendingPathComponent("sample.zip")
        try FileManager.default.moveItem(at: archive, to: placedArchive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [placedArchive.path]
        model.open(try FileEntry(url: placedArchive))
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        try await waitUntilLoaded(browser)

        model.leftPanel.archiveSelection = Set(browser.items.map(\.path))
        let both = try model.prepareArchiveSelectionExtraction()
        model.confirmArchiveSelectionExtraction(both)
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.errorMessage)
        let bothRow = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(bothRow.outcome, .completed)
        XCTAssertEqual(bothRow.compactDetail,
                       "sample.zip: " + L10n.string("status.items", 2) + " → " + destination.lastPathComponent)
        XCTAssertEqual(bothRow.detail, L10n.string("transfers.completed") + " — " + placedArchive.path
                       + ": folder, standalone.txt → " + both.destination.path)

        try FileManager.default.removeItem(at: destination.appendingPathComponent("folder"))
        browser.open(try XCTUnwrap(browser.items.first(where: { $0.name == "folder" })))
        model.leftPanel.archiveSelection = [try XCTUnwrap(browser.items.first { $0.name == "note.txt" }).path]
        let note = try model.prepareArchiveSelectionExtraction()
        model.confirmArchiveSelectionExtraction(note)
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.errorMessage)
        let noteRow = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertNotEqual(noteRow.id, bothRow.id)
        XCTAssertEqual(noteRow.compactDetail, "sample.zip: note.txt → " + destination.lastPathComponent)
        XCTAssertEqual(noteRow.detail, L10n.string("transfers.completed") + " — " + placedArchive.path
                       + ": folder/note.txt → " + note.destination.path)
        model.leftPanel.leaveArchive()
    }

    @MainActor
    func testAppModelAcceptsMixedFileAndFolderExtractionSelection() async throws {
        let root = try temporaryDirectory()
        let destination = try temporaryDirectory()
        let archive = try makeArchive([
            ("folder/note.txt", .file, Data("note".utf8)),
            ("standalone.txt", .file, Data("standalone".utf8))
        ])
        let placedArchive = root.appendingPathComponent("sample.zip")
        try FileManager.default.moveItem(at: archive, to: placedArchive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [placedArchive.path]
        model.open(try FileEntry(url: placedArchive))
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        try await waitUntilLoaded(browser)

        model.leftPanel.archiveSelection = Set(browser.items.map(\.path))
        XCTAssertNil(model.archiveExtractionUnavailableReason)
        let plan = try model.prepareArchiveSelectionExtraction()
        XCTAssertEqual(plan.paths, ["folder", "folder/note.txt", "standalone.txt"])
        try await plan.execute(using: model.operations, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/note.txt")), Data("note".utf8))
        try model.history.undo()
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("standalone.txt").path))
        model.leftPanel.leaveArchive()
    }

    @MainActor
    func testZIPPanelBackForwardRestoresArchiveAndNestedFolderWithFullBreadcrumbs() async throws {
        let archive = try makeArchive([("nested/file.txt", .file, Data("zip".utf8))])
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let panel = PanelModel(directory: parent)
        try await waitForPanel(panel)
        panel.enterArchive(at: archive)
        for _ in 0..<300 where panel.archiveBrowser?.isLoading == true { try await Task.sleep(for: .milliseconds(10)) }
        panel.navigateArchiveBreadcrumb(to: ["nested"])
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["nested"]))
        XCTAssertTrue(panel.archiveBreadcrumbs.contains { $0.address == .directory(parent) })
        XCTAssertEqual(panel.archiveBreadcrumbs.suffix(2).map(\.title), [archive.lastPathComponent, "nested"])
        panel.goBack()
        for _ in 0..<300 where panel.archiveBrowser?.isLoading == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.goBack()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        panel.goForward()
        for _ in 0..<300 where panel.archiveBrowser?.isLoading == true { try await Task.sleep(for: .milliseconds(10)) }
        panel.goForward()
        for _ in 0..<300 where panel.archiveBrowser?.isLoading == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["nested"]))
        panel.leaveArchive()
        try await waitForPanel(panel)
    }

    @MainActor
    func testPanelFilterPreservesArchiveSelectionAndOnlyExposesVisibleTargets() async throws {
        let archive = try makeArchive([
            ("keep.txt", .file, Data()), ("hidden.txt", .file, Data())
        ])
        let panel = PanelModel(directory: archive.deletingLastPathComponent())
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        defer { panel.leaveArchive() }
        // libarchive panel selections use opaque navigation keys, not display paths.
        let keepID = try XCTUnwrap(browser.visibleItems.first { $0.name == "keep.txt" }?.path)
        let hiddenID = try XCTUnwrap(browser.visibleItems.first { $0.name == "hidden.txt" }?.path)
        XCTAssertNotEqual(keepID, "keep.txt")
        panel.archiveSelection = [keepID, hiddenID]
        panel.quickSearchQuery = "keep"
        XCTAssertEqual(panel.archiveSelection, [keepID, hiddenID])
        XCTAssertEqual(panel.visibleArchiveSelection, [keepID])
        XCTAssertEqual(panel.visibleSelectedItemCount, 1)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 1)
        panel.moveQuickSearchPreview(by: 1)
        XCTAssertEqual(panel.archiveSelection, [keepID, hiddenID])
        panel.quickSearchQuery = "no-match"
        XCTAssertTrue(panel.visibleArchiveSelection.isEmpty)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 2)
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.visibleArchiveSelection, panel.archiveSelection)
    }

    @MainActor
    func testBrowserModelKeepsIndependentBackForwardNavigation() async throws {
        let archive = try makeArchive([
            ("first/a.txt", .file, Data()),
            ("second/b.txt", .file, Data())
        ])
        let model = ArchiveBrowserModel(archiveURL: archive)
        try await waitUntilLoaded(model)
        XCTAssertEqual(model.items.map(\.name), ["first", "second"])

        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "first" })))
        XCTAssertEqual(model.currentPathComponents, ["first"])
        XCTAssertEqual(model.items.map(\.name), ["a.txt"])
        model.goBack()
        XCTAssertEqual(model.currentPath, "")
        model.goForward()
        XCTAssertEqual(model.currentPathComponents, ["first"])
        model.goToBreadcrumb([])
        XCTAssertEqual(model.currentPath, "")
        XCTAssertFalse(model.canGoForward)
        model.dismiss()
    }

    @MainActor
    func testSelectAllFilePathsContainsOnlyFilesVisibleInCurrentZIPFolder() async throws {
        let archive = try makeArchive([
            ("folder/one.txt", .file, Data("one".utf8)),
            ("folder/two.txt", .file, Data("two".utf8)),
            ("folder/nested/three.txt", .file, Data("three".utf8)),
            ("root.txt", .file, Data("root".utf8))
        ])
        let model = ArchiveBrowserModel(archiveURL: archive)
        try await waitUntilLoaded(model)

        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "folder" })))
        XCTAssertEqual(model.selectableFilePaths, [key("folder/one.txt"), key("folder/two.txt")])

        model.goBack()
        XCTAssertEqual(model.selectableFilePaths, [key("root.txt")])
        model.dismiss()
    }

    @MainActor
    func testLiveFilterProjectsLoadedNamesPrunesSelectionAndResetsOnNavigation() async throws {
        let archive = try makeArchive([
            ("folder/Movie title 2024.mkv", .file, Data()),
            ("folder/literal*star.txt", .file, Data()),
            ("outside.txt", .file, Data())
        ])
        let model = ArchiveBrowserModel(archiveURL: archive)
        try await waitUntilLoaded(model)
        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "folder" })))
        XCTAssertTrue(model.canGoParent)

        model.openFilter(focus: false)
        XCTAssertTrue(model.isFilterPresented)
        XCTAssertFalse(model.shouldFocusFilterField)
        XCTAssertEqual(model.filterFocusRequest, 0)
        model.closeFilter()
        model.openFilter()
        XCTAssertEqual(model.filterFocusRequest, 1)
        XCTAssertTrue(model.shouldFocusFilterField)
        model.closeFilter()
        model.openFilter()
        XCTAssertEqual(model.filterFocusRequest, 2)
        model.filterQuery = "movie*2024"
        XCTAssertTrue(model.visibleItems.isEmpty, "A mask with * must match the whole name (#214)")
        model.filterQuery = "movie*2024*"
        let movie = try XCTUnwrap(model.visibleItems.first)
        XCTAssertEqual(movie.name, "Movie title 2024.mkv")
        let hidden = try XCTUnwrap(model.items.first(where: { $0.name == "literal*star.txt" }))
        XCTAssertEqual(model.visibleSelection(from: [movie.path, hidden.path]), [movie.path])
        model.filterQuery = #"literal\*"#
        XCTAssertEqual(model.visibleItems.map(\.name), ["literal*star.txt"])
        XCTAssertEqual(model.selectableFilePaths, [hidden.path])

        model.filterQuery = "no-match"
        XCTAssertTrue(model.visibleItems.isEmpty)
        model.cancelFilter()
        XCTAssertTrue(model.isFilterPresented)
        XCTAssertEqual(model.filterQuery, "")
        model.cancelFilter()
        XCTAssertFalse(model.isFilterPresented)

        model.openFilter()
        model.filterQuery = "movie"
        model.goToParent()
        XCTAssertEqual(model.currentPath, "")
        XCTAssertEqual(model.filterQuery, "")
        XCTAssertFalse(model.isFilterPresented)
        model.dismiss()
    }

    func testSafetyPolicyAllowsOrdinaryLargeArchivesButBoundsOverflowAndReservesDisk() throws {
        XCTAssertGreaterThanOrEqual(ArchiveIndex.maximumEntries, 100_000)
        XCTAssertGreaterThanOrEqual(ArchiveIndex.maximumArchiveBytes, 5_000_000_000)
        XCTAssertEqual(try ArchiveSafetyPolicy.add(2_000_000_000, to: 3_000_000_000), 5_000_000_000)
        XCTAssertFalse(ArchiveSafetyPolicy.requiresConfirmation(expanded: 5_000_000_000, archive: 5_000_000_000))
        XCTAssertFalse(ArchiveSafetyPolicy.requiresConfirmation(expanded: 255 * 1024 * 1024, archive: 1))
        XCTAssertTrue(ArchiveSafetyPolicy.requiresConfirmation(expanded: 256 * 1024 * 1024, archive: 200_000))
        XCTAssertThrowsError(try ArchiveSafetyPolicy.add(UInt64.max, to: 1))
        XCTAssertThrowsError(try ArchiveSafetyPolicy.add(1, to: ArchiveIndex.maximumExpandedBytes))
        try ArchiveSafetyPolicy.requireSpace(2_000_000_000, available: 2_000_000_000 + ArchiveSafetyPolicy.diskReserve)
        XCTAssertThrowsError(try ArchiveSafetyPolicy.requireSpace(2_000_000_000, available: 2_000_000_000))
        XCTAssertThrowsError(try ArchiveSafetyPolicy.requireSpace(0, available: ArchiveSafetyPolicy.diskReserve - 1))
    }

    @MainActor
    func testDiskSpaceFailureBeforeStagingAndDuringCopyLeavesDestinationUnchanged() async throws {
        let destination = try temporaryDirectory()
        let archive = try makeArchive([("payload", .file, Data(repeating: 42, count: 128 * 1024))])
        let index = try ArchiveIndex.open(archive)
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        // A full volume before staging, then one that fills up once staging has started.
        let volumes: [ArchiveSafetyPolicy.SpaceReader] = [
            { _, _ in 0 },
            { _, url in ArchiveSelectionTestSupport.isStaging(url) ? 0 : UInt64.max }
        ]
        for availableSpace in volumes {
            let history = OperationHistory()
            do {
                try await ArchiveSelectionTestSupport.extract(index.items(in: ""), of: index, to: destination, history: history,
                                                              availableSpace: availableSpace)
                XCTFail("Expected insufficient space")
            } catch {
                XCTAssertEqual(error as? ArchiveBrowserError, .insufficientSpace)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
            XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
            XCTAssertFalse(history.canUndo)
        }
    }

    @MainActor
    func testCompressionBombRequiresApprovalBeforeIndexOrCopyAndRemainsCancellable() async throws {
        let archiveURL = try temporaryDirectory().appendingPathComponent("ratio.zip")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        try archive.addEntry(with: "zeros.bin", type: .file, uncompressedSize: Int64(256 * 1024 * 1024),
                             compressionMethod: .deflate, bufferSize: 64 * 1024) { _, count in
            Data(repeating: 0, count: count)
        }
        XCTAssertThrowsError(try ArchiveIndex.open(archiveURL)) {
            guard case ArchiveBrowserError.expansionConfirmationRequired = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        let index = try ArchiveIndex.open(archiveURL, expansionApproved: true)
        let items = try index.items(in: "")
        let destination = try temporaryDirectory()
        let plan = try ArchiveSelectionExtractionPlan(archive: archiveURL, paths: ArchiveSelectionTestSupport.paths(of: items, in: index),
                                                      destination: destination, sizes: items.map(\.size))
        XCTAssertTrue(plan.requiresExpansionConfirmation)
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("Expected a confirmation")
        } catch {
            guard case ArchiveBrowserError.expansionConfirmationRequired = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { update in
                if (update.completedBytes ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }, approveExpansion: true)
            XCTFail("Expected cancelled streaming extraction")
        } catch {
            XCTAssertTrue(ArchiveSelectionTestSupport.isCleanCancellation(error), "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
        XCTAssertFalse(history.canUndo)
    }

    func testSelectedExtractionCancelsDuringStagingAndRemovesTemporaryOutput() async throws {
        let archiveURL = try makeArchive([("payload", .file, Data(repeating: 42, count: 128 * 1024))])
        let identity = try ArchiveIndex.identity(of: archiveURL)
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("range-commander-selected-") })
        let task = Task.detached {
            try SystemArchiveService().stageSelectedEntries(archive: archiveURL, paths: ["payload"], expectedIdentity: identity) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; XCTFail("Expected cancelled staging") }
        catch { XCTAssertEqual(error as? ArchiveServiceError, .cancelled) }
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("range-commander-selected-") })
        XCTAssertEqual(after, before)
    }

    private func key(_ path: String) -> String { path.utf8.map { String(format: "%02x", $0) }.joined() }

    private func makeArchive(_ entries: [(String, Entry.EntryType, Data)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommander-ZIP-\(UUID().uuidString).zip")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, type, data) in entries {
            try archive.addEntry(
                with: path,
                type: type,
                uncompressedSize: Int64(data.count),
                bufferSize: 256
            ) { position, size in
                let start = Int(position)
                guard start < data.count else { return Data() }
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        artifacts.append(url)
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommander-ZIP-Test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        artifacts.append(url)
        return url
    }

    @MainActor
    private func waitForPanel(_ panel: PanelModel) async throws {
        for _ in 0..<200 {
            if !panel.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Panel did not finish loading")
    }

    @MainActor
    private func waitUntilLoaded(_ model: ArchiveBrowserModel) async throws {
        for _ in 0..<200 {
            if !model.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("ZIP browser did not finish loading")
    }
}
