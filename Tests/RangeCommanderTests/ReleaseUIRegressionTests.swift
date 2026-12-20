import AppKit
import Foundation
import XCTest
import ZIPFoundation
@testable import RangeCommander

@MainActor
final class ReleaseUIRegressionTests: XCTestCase {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCReleaseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func model() -> AppModel {
        let defaults = try! isolatedTestDefaults().defaults
        // Existing operation regressions deliberately select immediate transfer mode.
        defaults.set(false, forKey: "confirmCopyAndMove")
        return AppModel(userDefaults: defaults)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for app state")
    }

    func testZIPAndCorruptZIPOpenInSamePanelWithoutExternalFallback() async throws {
        let root = try sandbox()
        let file = root.appendingPathComponent("member.txt")
        try Data("archive member".utf8).write(to: file)
        let zip = root.appendingPathComponent("sample.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        try archive.addEntry(with: "member.txt", fileURL: file)
        let app = model()
        app.leftPanel.navigate(to: root)
        try await wait { !app.leftPanel.isLoading }
        app.open(try FileEntry(url: zip))
        let browser = try XCTUnwrap(app.leftPanel.archiveBrowser)
        try await wait { !browser.isLoading }
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(browser.visibleItems.map(\.name), ["member.txt"])
        XCTAssertEqual(app.leftPanel.directory, root.standardizedFileURL)
        app.leftPanel.leaveArchive()
        try await wait { !app.leftPanel.isLoading }
        let corrupt = root.appendingPathComponent("corrupt.zip")
        try Data("not a ZIP".utf8).write(to: corrupt)
        app.open(try FileEntry(url: corrupt))
        let failedBrowser = try XCTUnwrap(app.leftPanel.archiveBrowser)
        try await wait { !failedBrowser.isLoading }
        XCTAssertNotNil(failedBrowser.errorMessage)
        XCTAssertTrue(failedBrowser.visibleItems.isEmpty)
        app.leftPanel.leaveArchive()
    }

    func testF5InLocalZIPUsesDisabledCopyAvailabilityAndDoesNotMutateFiles() async throws {
        let root = try sandbox()
        let member = root.appendingPathComponent("member.txt")
        let destination = root.appendingPathComponent("destination")
        let contents = Data("archive member remains read-only to F5".utf8)
        try contents.write(to: member)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let zip = root.appendingPathComponent("sample.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        try archive.addEntry(with: "member.txt", fileURL: member)

        let app = model()
        app.leftPanel.navigate(to: root)
        app.rightPanel.navigate(to: destination)
        try await wait { !app.leftPanel.isLoading && !app.rightPanel.isLoading }
        app.activate(.left)
        app.leftPanel.selection = [try FileEntry(url: zip).id]
        app.open(try FileEntry(url: zip))
        let browser = try XCTUnwrap(app.leftPanel.archiveBrowser)
        try await wait { !browser.isLoading }

        XCTAssertTrue(app.leftPanel.isBrowsingArchive)
        XCTAssertEqual(browser.visibleItems.map(\.name), ["member.txt"])
        app.leftPanel.archiveSelection = ["member.txt"]
        XCTAssertFalse(app.canInvokeCopySelection)

        app.copySelectionFromShortcut()
        app.copySelectionFromShortcut()

        XCTAssertNil(app.errorMessage)
        XCTAssertNil(app.mutationState)
        XCTAssertTrue(app.completedTransfers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: member), contents)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        app.leftPanel.leaveArchive()
    }

    func testFunctionBarArchiveContextAndReadOnlyDestinationReasons() async throws {
        let root = try sandbox()
        let file = root.appendingPathComponent("member.txt")
        try Data("test".utf8).write(to: file)
        let zip = root.appendingPathComponent("sample.zip")
        let archive = try Archive(url: zip, accessMode: .create)
        try archive.addEntry(with: "member.txt", fileURL: file)
        let app = model()
        app.leftPanel.navigate(to: root)
        app.rightPanel.navigate(to: root)
        try await wait { !app.leftPanel.isLoading && !app.rightPanel.isLoading }
        app.activate(.left)
        app.open(try FileEntry(url: zip))
        let browser = try XCTUnwrap(app.leftPanel.archiveBrowser)
        try await wait { !browser.isLoading }
        XCTAssertEqual(app.functionBarTitleKey(.copy), "toolbar.extract")
        XCTAssertEqual(app.fileCommandMenuTitleKey(.copy), "toolbar.extract")
        XCTAssertNotNil(app.fileCommandDisabledReason(.move))
        app.activate(.right)
        app.rightPanel.selection = [try FileEntry(url: file).id]
        XCTAssertEqual(app.functionBarTitleKey(.copy), "toolbar.copy")
        XCTAssertEqual(app.fileCommandMenuTitleKey(.copy), AppShortcuts.Command.copy.titleKey)
        XCTAssertEqual(app.fileCommandDisabledReason(.copy), L10n.string("command.disabled.archiveTarget"))
        XCTAssertEqual(app.fileCommandDisabledReason(.move), L10n.string("command.disabled.archiveTarget"))
        app.showSearchSheet = true
        XCTAssertEqual(app.fileCommandDisabledReason(.copy), L10n.string("command.disabled.unavailable"))
        app.leftPanel.leaveArchive()
        for locale in [Locale(identifier: "cs"), Locale(identifier: "en")] {
            XCTAssertNotEqual(L10n.string("command.disabled.archiveTarget", locale: locale), "command.disabled.archiveTarget")
        }
    }

    func testUnreadable7zAndRARStayInApplicationWithoutExternalFallback() async throws {
        let root = try sandbox()
        let app = model()
        app.leftPanel.navigate(to: root)
        try await wait { !app.leftPanel.isLoading }
        for name in ["unsupported.7z", "unsupported.rar"] {
            let archive = root.appendingPathComponent(name)
            let bytes = Data("unreadable archive".utf8)
            try bytes.write(to: archive)
            app.open(try FileEntry(url: archive))
            let browser = try XCTUnwrap(app.leftPanel.archiveBrowser, "Known archive extensions must use the in-app reader")
            try await wait { !browser.isLoading }
            XCTAssertNotNil(browser.errorMessage)
            XCTAssertNotNil(app.leftPanel.loadError)
            XCTAssertFalse(app.leftPanel.isBrowsingArchive)
            XCTAssertEqual(app.leftPanel.directory, root.standardizedFileURL)
            XCTAssertEqual(try Data(contentsOf: archive), bytes)
        }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["unsupported.7z", "unsupported.rar"])
    }

    @MainActor private final class OpenedURLs { var paths: [String] = [] }

    /// Records default-application opens so no test ever starts another app.
    private func recordDefaultApplicationOpens(_ app: AppModel) -> OpenedURLs {
        let recorder = OpenedURLs()
        app.openWithDefaultApplication = { url in
            recorder.paths.append(url.standardizedFileURL.path)
            return true
        }
        return recorder
    }

    private func writeZIP(_ url: URL, entries: [(String, String)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, text) in entries {
            let bytes = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
            }
        }
    }

    /// `createFlags` is e.g. `-cjf` for bzip2, `-czf` for gzip; `compression`
    /// adds a bsdtar option such as `--lzip`, `--lzma` or `-Z`.
    private func writeTar(_ url: URL, createFlags: String, compression: [String] = [], member: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = compression + [createFlags, url.path, "-C", member.deletingLastPathComponent().path, member.lastPathComponent]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func leaveArchiveIfEntered(_ app: AppModel) async throws {
        guard let browser = app.leftPanel.archiveBrowser else { return }
        try await wait { !browser.isLoading }
        app.leftPanel.leaveArchive()
        try await wait { !app.leftPanel.isLoading && app.leftPanel.archiveBrowser == nil }
    }

    /// #180: ZIP-based documents must open in their default application on
    /// double-click and Return, not be entered as archives by content.
    func testZIPBasedDocumentsOpenInDefaultApplicationFromDoubleClickAndReturn() async throws {
        let root = try sandbox()
        let docx = root.appendingPathComponent("report.docx")
        try writeZIP(docx, entries: [("[Content_Types].xml", "<Types/>"), ("word/document.xml", "<w:document/>")])
        let epub = root.appendingPathComponent("book.epub")
        try writeZIP(epub, entries: [("mimetype", "application/epub+zip"), ("META-INF/container.xml", "<container/>")])
        let app = model()
        let opened = recordDefaultApplicationOpens(app)
        app.leftPanel.navigate(to: root)
        try await wait { !app.leftPanel.isLoading }
        for document in [docx, epub] {
            let entry = try XCTUnwrap(app.leftPanel.entries.first { $0.url.path == document.path })
            app.open(entry) // Table double-click callback.
            XCTAssertNil(app.leftPanel.archiveBrowser, "\(document.lastPathComponent) must not be entered as an archive")
            XCTAssertEqual(opened.paths.last, document.standardizedFileURL.path)
            try await leaveArchiveIfEntered(app)

            app.leftPanel.selection = [entry.id]
            app.openSelection() // Shared Return/Enter activation.
            XCTAssertNil(app.leftPanel.archiveBrowser, "\(document.lastPathComponent) must not be entered as an archive")
            XCTAssertEqual(opened.paths.last, document.standardizedFileURL.path)
            try await leaveArchiveIfEntered(app)
        }
        XCTAssertEqual(opened.paths, [docx, docx, epub, epub].map(\.standardizedFileURL.path))
        XCTAssertNil(app.errorMessage)
    }

    /// Files with an archive extension, including bzip2 tars, keep entering the
    /// in-app archive browser on double-click and Return.
    func testArchiveExtensionsIncludingBzip2TarsEnterArchiveFromDoubleClickAndReturn() async throws {
        let root = try sandbox()
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let member = source.appendingPathComponent("member.txt")
        try Data("archive member".utf8).write(to: member)
        let zip = root.appendingPathComponent("sample.zip")
        try writeZIP(zip, entries: [("member.txt", "archive member")])
        let tarBzip2 = root.appendingPathComponent("sample.tar.bz2")
        try writeTar(tarBzip2, createFlags: "-cjf", member: member)
        var archives = [zip, tarBzip2, root.appendingPathComponent("sample.tbz2"), root.appendingPathComponent("sample.tbz")]
        for alias in archives.suffix(2) { try FileManager.default.copyItem(at: tarBzip2, to: alias) }
        // Compressed tars that Return used to enter only through the content probe.
        for (compression, names) in [(["--lzip"], ["sample.tar.lz", "sample.tlz"]),
                                     (["--lzma"], ["sample.tar.lzma"]),
                                     (["-Z"], ["sample.tar.Z", "sample.taz"])] {
            let first = root.appendingPathComponent(names[0])
            try writeTar(first, createFlags: "-cf", compression: compression, member: member)
            archives.append(first)
            for alias in names.dropFirst().map(root.appendingPathComponent) {
                try FileManager.default.copyItem(at: first, to: alias)
                archives.append(alias)
            }
        }
        let app = model()
        let opened = recordDefaultApplicationOpens(app)
        app.leftPanel.navigate(to: root)
        try await wait { !app.leftPanel.isLoading }
        for archive in archives {
            XCTAssertTrue(ArchiveIndex.isBrowsableExtension(archive), archive.lastPathComponent)
            for viaReturn in [false, true] {
                let entry = try XCTUnwrap(app.leftPanel.entries.first { $0.url.path == archive.path })
                if viaReturn {
                    app.leftPanel.selection = [entry.id]
                    app.openSelection()
                } else {
                    app.open(entry)
                }
                let browser = try XCTUnwrap(app.leftPanel.archiveBrowser, archive.lastPathComponent)
                try await wait { !browser.isLoading }
                XCTAssertNil(browser.errorMessage, archive.lastPathComponent)
                XCTAssertEqual(browser.visibleItems.map(\.name), ["member.txt"], archive.lastPathComponent)
                XCTAssertTrue(app.leftPanel.isBrowsingArchive)
                try await leaveArchiveIfEntered(app)
            }
        }
        XCTAssertEqual(opened.paths, [])
    }

    /// #180: "Open as Archive" enters any archive recognized by its content,
    /// only for one local file outside an archive and remote panels.
    func testOpenAsArchiveEntersArchivesByContentForOneLocalFile() async throws {
        for locale in [Locale(identifier: "cs"), Locale(identifier: "en")] {
            XCTAssertNotEqual(L10n.string("archive.openAsArchive", locale: locale), "archive.openAsArchive")
        }
        let root = try sandbox()
        let docx = root.appendingPathComponent("report.docx")
        try writeZIP(docx, entries: [("[Content_Types].xml", "<Types/>"), ("word/document.xml", "<w:document/>")])
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let member = source.appendingPathComponent("readme.txt")
        try Data("inside tar.gz".utf8).write(to: member)
        let disguised = root.appendingPathComponent("payload.dat")
        try writeTar(disguised, createFlags: "-czf", member: member)
        let plain = root.appendingPathComponent("plain.dat")
        try Data("not an archive".utf8).write(to: plain)
        let app = model()
        let opened = recordDefaultApplicationOpens(app)
        let panel = app.leftPanel
        panel.navigate(to: root)
        try await wait { !panel.isLoading }
        func entry(_ url: URL) throws -> FileEntry { try XCTUnwrap(panel.entries.first { $0.url.path == url.path }) }

        panel.selection = []
        XCTAssertFalse(app.canOpenSelectionAsArchive(in: panel), "No selection")
        panel.selection = [try entry(source).id]
        XCTAssertFalse(app.canOpenSelectionAsArchive(in: panel), "Folder")
        panel.selection = [try entry(docx).id, try entry(disguised).id]
        XCTAssertFalse(app.canOpenSelectionAsArchive(in: panel), "Several files")
        app.openSelectionAsArchive()
        XCTAssertNil(panel.archiveBrowser)

        for (archive, names) in [(docx, ["[Content_Types].xml", "word"]), (disguised, ["readme.txt"])] {
            panel.selection = [try entry(archive).id]
            XCTAssertTrue(app.canOpenSelectionAsArchive(in: panel), archive.lastPathComponent)
            app.openSelectionAsArchive()
            let browser = try XCTUnwrap(panel.archiveBrowser, archive.lastPathComponent)
            try await wait { !browser.isLoading }
            XCTAssertNil(browser.errorMessage, archive.lastPathComponent)
            XCTAssertEqual(Set(browser.visibleItems.map(\.name)), Set(names), archive.lastPathComponent)
            XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
            XCTAssertFalse(app.canOpenSelectionAsArchive(in: panel), "Inside an archive")
            try await leaveArchiveIfEntered(app)
        }

        panel.selection = [try entry(plain).id]
        app.openSelectionAsArchive()
        let failed = try XCTUnwrap(panel.archiveBrowser)
        try await wait { !failed.isLoading }
        XCTAssertNotNil(failed.errorMessage)
        XCTAssertNotNil(panel.loadError)
        XCTAssertFalse(panel.isBrowsingArchive)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(root.standardizedFileURL))
        XCTAssertEqual(try Data(contentsOf: plain), Data("not an archive".utf8))

        panel.attachSMBReadOnly(at: root, label: "SMB", location: try RemoteLocation(scheme: .smb, host: "example.invalid"))
        try await wait { !panel.isLoading }
        panel.selection = [try entry(docx).id]
        XCTAssertFalse(app.canOpenSelectionAsArchive(in: panel), "Remote panel")
        app.openSelectionAsArchive()
        XCTAssertNil(panel.archiveBrowser)
        XCTAssertEqual(opened.paths, [])
    }

    func testUnmountFallsBackAndDoesNotConfuseSiblingPath() async throws {
        let root = try sandbox()
        let mounted = root.appendingPathComponent("disk")
        let sibling = root.appendingPathComponent("disk-two")
        try FileManager.default.createDirectory(at: mounted, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        let app = model()
        app.leftPanel.navigate(to: mounted)
        app.rightPanel.navigate(to: sibling)
        try await wait { !app.leftPanel.isLoading && !app.rightPanel.isLoading }
        app.leftPanel.handleUnmount(of: mounted)
        app.rightPanel.handleUnmount(of: mounted)
        try await wait { !app.leftPanel.isLoading }
        XCTAssertEqual(app.leftPanel.directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertEqual(app.rightPanel.directory, sibling.standardizedFileURL)
        app.leftPanel.goBack()
        try await wait { !app.leftPanel.isLoading }
        XCTAssertNotEqual(app.leftPanel.directory, mounted.standardizedFileURL)
    }

    func testRealCopyMoveHistoryRemovalAndThreeMinuteExpiryKeepFiles() async throws {
        let root = try sandbox()
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("small.txt")
        let bytes = Data("small SSD file".utf8)
        try bytes.write(to: source)
        let app = model()
        app.leftPanel.navigate(to: left); app.rightPanel.navigate(to: right)
        try await wait { !app.leftPanel.isLoading && !app.rightPanel.isLoading }
        app.leftPanel.selection = [try FileEntry(url: source).id]
        let start = Date()
        app.copySelection()
        try await wait { app.mutationState == nil && !app.completedTransfers.isEmpty }
        print("Small local copy took \(Date().timeIntervalSince(start)) seconds")
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        let copied = right.appendingPathComponent("small.txt")
        XCTAssertEqual(try Data(contentsOf: copied), bytes)
        let row = try XCTUnwrap(app.completedTransfers.first)
        XCTAssertTrue(row.succeeded)
        app.expireCompletedTransfers(now: row.completedAt.addingTimeInterval(179))
        XCTAssertEqual(app.completedTransfers.count, 1)
        app.removeCompletedTransfer(row.id)
        XCTAssertTrue(app.completedTransfers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: copied), bytes)
        let moveSource = left.appendingPathComponent("move.txt")
        try bytes.write(to: moveSource)
        app.leftPanel.load()
        try await wait { !app.leftPanel.isLoading }
        app.leftPanel.selection = [try FileEntry(url: moveSource).id]
        app.moveSelection()
        try await wait { app.mutationState == nil && !app.completedTransfers.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: moveSource.path))
        let moved = right.appendingPathComponent("move.txt")
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        let moveRow = try XCTUnwrap(app.completedTransfers.first)
        app.expireCompletedTransfers(now: moveRow.completedAt.addingTimeInterval(180))
        XCTAssertTrue(app.completedTransfers.isEmpty)
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
    }

    func testRowCopyPreviewCopiesOnlyConfirmedFileAndMarksComparisonStale() async throws {
        let root = try sandbox()
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try Data("one".utf8).write(to: left.appendingPathComponent("one.txt"))
        try Data("two".utf8).write(to: left.appendingPathComponent("two.txt"))
        let defaults = try! isolatedTestDefaults().defaults
        let app = AppModel(previewService: QuickLookPreviewService(), userDefaults: defaults,
            folderComparisonPermissionRequester: { url, _ in .granted(url) })
        app.leftPanel.navigate(to: left); app.rightPanel.navigate(to: right)
        try await wait { !app.leftPanel.isLoading && !app.rightPanel.isLoading }
        app.startFolderComparison()
        try await wait { !app.isFolderComparisonRunning }
        app.beginFolderRowCopy("one.txt", direction: .leftToRight)
        try await wait { if case .preview = app.folderComparisonPresentation?.copyFlow { return true }; return false }
        guard case .preview(let plan) = app.folderComparisonPresentation?.copyFlow else { return XCTFail("Missing preview") }
        XCTAssertEqual(plan.files.map(\.relativePath), ["one.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("one.txt").path))
        app.confirmFolderCopyPlan()
        try await wait { app.folderComparisonPresentation?.isStale == true }
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("one.txt")), Data("one".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("two.txt").path))
        app.refreshFolderComparison()
        try await wait { !app.isFolderComparisonRunning }
        XCTAssertFalse(try XCTUnwrap(app.folderComparisonPresentation).isStale)
        app.dismissFolderComparison()
    }
}
