import CryptoKit
import Darwin
import Foundation
import XCTest
import ZIPFoundation
@testable import RangeCommander

/// #208: Make Symbolic Link in Other Panel. Only disposable folders in the temporary directory
/// are used; no test touches the real Trash, Keychain, saved connections or servers.
extension RangeCommanderTests {
    // MARK: Fixtures

    private func symlinkFixture() throws -> (source: URL, destination: URL, file: URL, folder: URL) {
        let source = try temporaryDirectory()
        let destination = try temporaryDirectory()
        let file = source.appendingPathComponent("data.txt")
        try Data("original content".utf8).write(to: file)
        let folder = source.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("inner".utf8).write(to: folder.appendingPathComponent("inner.txt"))
        return (source, destination, file, folder)
    }

    private func symlinkHash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func symlinkKind(_ url: URL) -> mode_t? {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private func assertDestinationExists(_ body: @autoclosure () throws -> URL, _ label: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), label, file: file, line: line) { error in
            guard case FileManagerError.destinationExists = error else {
                return XCTFail("Expected destinationExists for \(label), got \(error)", file: file, line: line)
            }
        }
    }

    private func symlinkModel(source: URL, destination: URL) async throws -> AppModel {
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: source)
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.activate(.left)
        return model
    }

    private func selectEntries(_ names: [String], in panel: PanelModel) throws {
        panel.selection = Set(try names.map { name in
            try XCTUnwrap(panel.entries.first { $0.name == name }, "Missing \(name)").id
        })
    }

    // MARK: Creation

    func testSymbolicLinkStoresAbsoluteSourcePathForFileAndFolder() throws {
        let fixture = try symlinkFixture()
        let operations = SafeFileOperations(history: OperationHistory())
        let fileHash = try symlinkHash(fixture.file)

        let fileLink = try operations.createSymbolicLink(named: "data.txt", in: fixture.destination, pointingTo: fixture.file)
        let folderLink = try operations.createSymbolicLink(named: "folder link", in: fixture.destination, pointingTo: fixture.folder)

        XCTAssertEqual(fileLink, fixture.destination.appendingPathComponent("data.txt").standardizedFileURL)
        XCTAssertEqual(symlinkKind(fileLink), mode_t(S_IFLNK))
        XCTAssertEqual(symlinkKind(folderLink), mode_t(S_IFLNK))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fileLink.path), fixture.file.standardizedFileURL.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folderLink.path), fixture.folder.standardizedFileURL.path)
        XCTAssertTrue(fixture.file.path.hasPrefix("/"))
        XCTAssertEqual(try Data(contentsOf: fileLink), Data("original content".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folderLink.path), ["inner.txt"])
        XCTAssertEqual(try symlinkHash(fixture.file), fileHash)
        XCTAssertEqual(symlinkKind(fixture.folder), mode_t(S_IFDIR))
    }

    func testSymbolicLinkRefusesEveryExistingNameWithoutChange() throws {
        let fixture = try symlinkFixture()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let destination = fixture.destination
        let occupied = destination.appendingPathComponent("occupied")
        try Data("preserve".utf8).write(to: occupied)
        let existingFolder = destination.appendingPathComponent("existing folder", isDirectory: true)
        try FileManager.default.createDirectory(at: existingFolder, withIntermediateDirectories: false)
        let otherTarget = destination.appendingPathComponent("other-target")
        try Data("other".utf8).write(to: otherTarget)
        let existingLink = destination.appendingPathComponent("existing link")
        try FileManager.default.createSymbolicLink(atPath: existingLink.path, withDestinationPath: otherTarget.path)
        let dangling = destination.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent-\(UUID().uuidString)")
        let before = try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted()

        for name in ["occupied", "existing folder", "existing link", "dangling"] {
            assertDestinationExists(try operations.createSymbolicLink(named: name, in: destination, pointingTo: fixture.file), name)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: occupied), Data("preserve".utf8))
        XCTAssertEqual(symlinkKind(existingFolder), mode_t(S_IFDIR))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: existingLink.path), otherTarget.path)
        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path).hasPrefix("/nonexistent-"))
        XCTAssertFalse(history.canUndo)
    }

    func testSymbolicLinkRefusesCaseVariantNameOnCaseInsensitiveVolume() throws {
        let fixture = try symlinkFixture()
        let values = try fixture.destination.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        if values.volumeSupportsCaseSensitiveNames == true {
            throw XCTSkip("The temporary volume is case-sensitive")
        }
        let operations = SafeFileOperations(history: OperationHistory())
        let report = fixture.destination.appendingPathComponent("Report")
        try Data("keep".utf8).write(to: report)

        assertDestinationExists(try operations.createSymbolicLink(named: "REPORT", in: fixture.destination, pointingTo: fixture.file), "REPORT")

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), ["Report"])
        XCTAssertEqual(symlinkKind(report), mode_t(S_IFREG))
        XCTAssertEqual(try Data(contentsOf: report), Data("keep".utf8))
    }

    func testSymbolicLinkRejectsInvalidNames() throws {
        let fixture = try symlinkFixture()
        let operations = SafeFileOperations(history: OperationHistory())
        for name in ["", ".", "..", "a/b", "nul\0name"] {
            XCTAssertThrowsError(try operations.createSymbolicLink(named: name, in: fixture.destination, pointingTo: fixture.file)) { error in
                guard case FileManagerError.invalidName = error else {
                    return XCTFail("Expected invalidName for \(name.debugDescription), got \(error)")
                }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
    }

    func testSymbolicLinkRefusesDestinationFolderReplacedAfterCapture() throws {
        let fixture = try symlinkFixture()
        let operations = SafeFileOperations(history: OperationHistory())
        let identity = try FileObjectIdentity.capture(at: fixture.destination)
        let moved = fixture.destination.deletingLastPathComponent()
            .appendingPathComponent(fixture.destination.lastPathComponent + "-moved", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.destination, to: moved)
        addTeardownBlock { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: false)

        XCTAssertThrowsError(try operations.createSymbolicLink(named: "link", in: fixture.destination, pointingTo: fixture.file,
                                                                expectedParentIdentity: identity)) { error in
            guard case FileManagerError.itemChangedSinceOperation = error else {
                return XCTFail("Expected itemChangedSinceOperation, got \(error)")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), [])

        // A link at the destination path is never followed.
        try FileManager.default.removeItem(at: fixture.destination)
        try FileManager.default.createSymbolicLink(at: fixture.destination, withDestinationURL: moved)
        XCTAssertThrowsError(try operations.createSymbolicLink(named: "link", in: fixture.destination, pointingTo: fixture.file))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), [])
    }

    // MARK: Undo

    func testSymbolicLinkUndoRemovesOnlyTheLinkForFileAndFolderTargets() throws {
        let fixture = try symlinkFixture()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let fileHash = try symlinkHash(fixture.file)
        let innerHash = try symlinkHash(fixture.folder.appendingPathComponent("inner.txt"))

        let fileLink = try operations.createSymbolicLink(named: "file link", in: fixture.destination, pointingTo: fixture.file)
        let folderLink = try operations.createSymbolicLink(named: "folder link", in: fixture.destination, pointingTo: fixture.folder)
        XCTAssertEqual(history.nextDescription, L10n.string("undo.createSymbolicLink", "folder link"))

        try history.undo()
        XCTAssertNil(symlinkKind(folderLink))
        XCTAssertEqual(symlinkKind(fixture.folder), mode_t(S_IFDIR))
        XCTAssertEqual(try symlinkHash(fixture.folder.appendingPathComponent("inner.txt")), innerHash)

        try history.undo()
        XCTAssertNil(symlinkKind(fileLink))
        XCTAssertEqual(try symlinkHash(fixture.file), fileHash)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
    }

    func testSymbolicLinkUndoRefusesWhenTheLinkWasReplaced() throws {
        let fixture = try symlinkFixture()
        let otherTarget = fixture.source.appendingPathComponent("other.txt")
        try Data("other".utf8).write(to: otherTarget)
        let innerHash = try symlinkHash(fixture.folder.appendingPathComponent("inner.txt"))

        enum Replacement: CaseIterable { case sameTarget, differentTarget, regularFile }
        for replacement in Replacement.allCases {
            let history = OperationHistory()
            let operations = SafeFileOperations(history: history)
            let name = "link-\(replacement)"
            let link = try operations.createSymbolicLink(named: name, in: fixture.destination, pointingTo: fixture.folder)
            try FileManager.default.removeItem(at: link)
            switch replacement {
            case .sameTarget:
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: fixture.folder.path)
            case .differentTarget:
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: otherTarget.path)
            case .regularFile:
                try Data("user file".utf8).write(to: link)
            }

            XCTAssertThrowsError(try history.undo(), "\(replacement)") { error in
                guard case FileManagerError.itemChangedSinceOperation = error else {
                    return XCTFail("Expected itemChangedSinceOperation for \(replacement), got \(error)")
                }
            }
            switch replacement {
            case .sameTarget:
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), fixture.folder.path)
            case .differentTarget:
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), otherTarget.path)
            case .regularFile:
                XCTAssertEqual(symlinkKind(link), mode_t(S_IFREG))
                XCTAssertEqual(try Data(contentsOf: link), Data("user file".utf8))
            }
        }
        XCTAssertEqual(symlinkKind(fixture.folder), mode_t(S_IFDIR))
        XCTAssertEqual(try symlinkHash(fixture.folder.appendingPathComponent("inner.txt")), innerHash)
        XCTAssertEqual(try Data(contentsOf: otherTarget), Data("other".utf8))
    }

    // MARK: Command availability

    func testSymbolicLinkCommandIsDecidedFromTheListingAndChecksTheItemOnInvoke() async throws {
        let fixture = try symlinkFixture()
        let model = try await symlinkModel(source: fixture.source, destination: fixture.destination)
        let left = model.leftPanel

        left.selection = []
        XCTAssertNotNil(model.symbolicLinkUnavailableReason(in: left, panelID: .left))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        try selectEntries(["data.txt", "folder"], in: left)
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: left, panelID: .left),
                       L10n.string("symbolicLink.unavailable.selection"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        try selectEntries(["data.txt"], in: left)
        XCTAssertNil(model.symbolicLinkUnavailableReason(in: left, panelID: .left))
        XCTAssertTrue(model.canPerformMenuCommand(.symbolicLink))

        // Enablement does not read the disk: the listed item still counts after it is gone.
        try FileManager.default.removeItem(at: fixture.file)
        XCTAssertTrue(model.canPerformMenuCommand(.symbolicLink))
        model.performMenuCommand(.symbolicLink)
        XCTAssertFalse(model.showSymbolicLinkSheet)
        XCTAssertNil(model.symbolicLinkTarget)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
    }

    func testSymbolicLinkCommandIsUnavailableForArchiveAndRemotePanels() async throws {
        let fixture = try symlinkFixture()
        let zipURL = fixture.source.appendingPathComponent("set.zip")
        let archive = try Archive(url: zipURL, accessMode: .create)
        let bytes = Data("inside".utf8)
        try archive.addEntry(with: "inner.txt", type: .file, uncompressedSize: Int64(bytes.count),
                             compressionMethod: .none) { offset, count in
            bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
        }
        let model = try await symlinkModel(source: fixture.source, destination: fixture.destination)
        let left = model.leftPanel
        try selectEntries(["data.txt"], in: left)
        XCTAssertNil(model.symbolicLinkUnavailableReason(in: left, panelID: .left))

        // Destination: FTP, SFTP and an archive.
        let ftpLocation = try RemoteLocation(scheme: .ftps, host: "links.example.test")
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: ftpLocation, session: RemoteSession(location: ftpLocation),
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 1, modified: nil)])
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: left, panelID: .left), L10n.string("symbolicLink.unavailable.remote"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        model.createTab(in: .right)
        let sftpLocation = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: 9, path: "/")
        model.rightPanel.attachSFTP(service: SFTPConnectionService(quarantine: .test), location: sftpLocation)
        XCTAssertTrue(model.rightPanel.isSFTPRemote)
        model.activate(.left)
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: left, panelID: .left), L10n.string("symbolicLink.unavailable.remote"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        model.createTab(in: .right)
        model.rightPanel.navigate(to: fixture.source)
        try await waitForPanel(model.rightPanel)
        model.rightPanel.enterArchive(at: zipURL)
        try await waitUntil("destination archive opens") {
            model.rightPanel.isBrowsingArchive && model.rightPanel.archiveBrowser?.isLoading == false && !model.rightPanel.isLoading
        }
        model.activate(.left)
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: left, panelID: .left), L10n.string("symbolicLink.unavailable.archive"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        // Source: an archive and an SFTP panel, with a local destination.
        model.createTab(in: .right)
        model.rightPanel.navigate(to: fixture.destination)
        try await waitForPanel(model.rightPanel)
        model.activate(.left)
        XCTAssertNil(model.symbolicLinkUnavailableReason(in: left, panelID: .left))
        left.enterArchive(at: zipURL)
        try await waitUntil("source archive opens") {
            left.isBrowsingArchive && left.archiveBrowser?.isLoading == false && !left.isLoading
        }
        left.selection = Set(left.entries.prefix(1).map(\.id))
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: left, panelID: .left), L10n.string("symbolicLink.unavailable.archive"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))

        model.createTab(in: .left)
        model.leftPanel.attachSFTP(service: SFTPConnectionService(quarantine: .test), location: sftpLocation)
        model.activate(.left)
        XCTAssertEqual(model.symbolicLinkUnavailableReason(in: model.leftPanel, panelID: .left),
                       L10n.string("symbolicLink.unavailable.remote"))
        XCTAssertFalse(model.canPerformMenuCommand(.symbolicLink))
        model.performMenuCommand(.symbolicLink)
        XCTAssertFalse(model.showSymbolicLinkSheet)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
    }

    // MARK: Sheet flow

    func testSymbolicLinkSheetCreatesInOtherPanelKeepsErrorsOpenAndUndoes() async throws {
        let fixture = try symlinkFixture()
        try Data("occupied".utf8).write(to: fixture.destination.appendingPathComponent("data.txt"))
        let model = try await symlinkModel(source: fixture.source, destination: fixture.destination)
        model.rightPanel.load()
        try await waitForPanel(model.rightPanel)
        try selectEntries(["data.txt"], in: model.leftPanel)
        let fileHash = try symlinkHash(fixture.file)

        model.performMenuCommand(.symbolicLink)
        XCTAssertTrue(model.showSymbolicLinkSheet)
        let target = try XCTUnwrap(model.symbolicLinkTarget)
        XCTAssertEqual(target.defaultName, "data.txt")
        XCTAssertEqual(target.source, fixture.file.standardizedFileURL)
        XCTAssertEqual(target.directory, fixture.destination.standardizedFileURL)
        XCTAssertTrue(model.hasBlockingModalPresentation)

        // The item's own name is taken in the other folder: the sheet stays open.
        XCTAssertEqual(model.createSymbolicLink(named: "data.txt"),
                       FileManagerError.destinationExists(fixture.destination.appendingPathComponent("data.txt")).localizedDescription)
        XCTAssertNotNil(model.createSymbolicLink(named: ".."))
        XCTAssertTrue(model.showSymbolicLinkSheet)
        XCTAssertEqual(try Data(contentsOf: fixture.destination.appendingPathComponent("data.txt")), Data("occupied".utf8))

        // Switching the active panel does not change the captured source and destination.
        model.activate(.right)
        XCTAssertNil(model.createSymbolicLink(named: "data link"))
        XCTAssertFalse(model.showSymbolicLinkSheet)
        XCTAssertNil(model.symbolicLinkTarget)
        let link = fixture.destination.appendingPathComponent("data link")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), fixture.file.path)
        try await waitForPanel(model.rightPanel)
        XCTAssertEqual(model.rightPanel.selectedEntries.map(\.name), ["data link"])

        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertNil(symlinkKind(link))
        XCTAssertEqual(try symlinkHash(fixture.file), fileHash)
    }

    /// #213: the other panel shows a folder opened through a link (`alias -> destination`). The
    /// link is made in the real folder, resolved once; the alias stays a link, an existing name
    /// there is still refused, and Undo removes only the new link.
    func testSymbolicLinkSheetCreatesInAnOtherFolderOpenedThroughALink() async throws {
        let fixture = try symlinkFixture()
        let alias = try temporaryDirectory().appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: fixture.destination.path)
        let occupied = fixture.destination.appendingPathComponent("taken")
        try FileManager.default.createSymbolicLink(atPath: occupied.path, withDestinationPath: fixture.folder.path)
        let model = try await symlinkModel(source: fixture.source, destination: alias)
        XCTAssertEqual(model.rightPanel.directory.lastPathComponent, "alias")
        try selectEntries(["data.txt"], in: model.leftPanel)
        let fileHash = try symlinkHash(fixture.file)

        model.performMenuCommand(.symbolicLink)
        XCTAssertTrue(model.showSymbolicLinkSheet, model.errorMessage ?? "")
        XCTAssertNotNil(model.createSymbolicLink(named: "taken"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: occupied.path), fixture.folder.path)
        XCTAssertNil(model.createSymbolicLink(named: "data link"))

        let link = fixture.destination.appendingPathComponent("data link")
        XCTAssertEqual(symlinkKind(link), mode_t(S_IFLNK))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), fixture.file.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), fixture.destination.path)
        try await waitForPanel(model.rightPanel)
        XCTAssertEqual(model.rightPanel.selectedEntries.map(\.name), ["data link"])

        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertNil(symlinkKind(link))
        XCTAssertEqual(try symlinkHash(fixture.file), fileHash)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), ["taken"])
    }

    func testSymbolicLinkSheetRefusesWhenTheOtherFolderWasReplaced() async throws {
        let fixture = try symlinkFixture()
        let model = try await symlinkModel(source: fixture.source, destination: fixture.destination)
        try selectEntries(["folder"], in: model.leftPanel)
        model.performMenuCommand(.symbolicLink)
        XCTAssertTrue(model.showSymbolicLinkSheet)

        let moved = fixture.destination.deletingLastPathComponent()
            .appendingPathComponent(fixture.destination.lastPathComponent + "-moved", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.destination, to: moved)
        addTeardownBlock { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: false)

        XCTAssertNotNil(model.createSymbolicLink(named: "folder"))
        XCTAssertTrue(model.showSymbolicLinkSheet)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), [])
        model.cancelSymbolicLinkSheet()
        XCTAssertFalse(model.showSymbolicLinkSheet)
        XCTAssertNil(model.symbolicLinkTarget)
    }
}
