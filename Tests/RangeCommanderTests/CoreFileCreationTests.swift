import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

extension RangeCommanderTests {
    func testSMBMountCheckPresentationUsesLocalizedStatusInBothLocales() {
        for language in ["en", "cs"] {
            let locale = Locale(identifier: language)
            let awaitingMount = L10n.string("smb.connection.systemOpened", locale: locale)
            XCTAssertTrue(SMBConnectionSheet.requiresMountCheck(statusMessage: awaitingMount, locale: locale))
            XCTAssertFalse(SMBConnectionSheet.requiresMountCheck(statusMessage: nil, locale: locale))
            XCTAssertFalse(SMBConnectionSheet.requiresMountCheck(statusMessage: L10n.string("smb.error.notMounted", locale: locale), locale: locale))
        }
    }

    func testLocalFileOperationsRejectRemoteSourceURL() async throws {
        let directory = try temporaryDirectory()
        let localFile = directory.appendingPathComponent("local.txt")
        try Data("keep".utf8).write(to: localFile)
        var components = URLComponents()
        components.scheme = "ftps"
        components.host = "secure.example.test"
        components.path = localFile.path
        let remoteURL = try XCTUnwrap(components.url)
        let operations = SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls())

        XCTAssertThrowsError(try operations.trash([remoteURL])) { error in
            guard case FileManagerError.unsafeDestination(let rejected) = error else {
                return XCTFail("Expected unsafeDestination, got \(error)")
            }
            XCTAssertEqual(rejected, remoteURL)
        }
        do {
            try await operations.copyAsync([remoteURL], to: directory, progress: { _ in })
            XCTFail("Remote source must not be copied by local FileManager")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(
                failure.message,
                FileManagerError.unsafeDestination(FileDropPlanner.physicalSystemAliasURL(remoteURL)).localizedDescription
            )
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: localFile), Data("keep".utf8))
    }

    func testUndoCreateDirectoryRefusesAfterDirectoryWasChanged() throws {
        let directory = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)

        try operations.createDirectory(named: "new-folder", in: directory)
        let created = directory.appendingPathComponent("new-folder", isDirectory: true)
        let laterFile = created.appendingPathComponent("later.txt")
        FileManager.default.createFile(atPath: laterFile.path, contents: Data("later".utf8))

        XCTAssertThrowsError(try history.undo())
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: laterFile.path))
    }

    func testCreateDirectoryAtomicallyRejectsExistingItemsAndSymlinksAndCreatesNewFolder() throws {
        let directory = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)

        try operations.createDirectory(named: "atomic-folder", in: directory)
        let created = directory.appendingPathComponent("atomic-folder", isDirectory: true)
        XCTAssertTrue((try FileManager.default.attributesOfItem(atPath: created.path)[.type] as? FileAttributeType) == .typeDirectory)

        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))

        let existingFile = directory.appendingPathComponent("occupied-file")
        try Data("preserve".utf8).write(to: existingFile)
        let existingDirectory = directory.appendingPathComponent("occupied-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDirectory, withIntermediateDirectories: false)
        let linkTarget = directory.appendingPathComponent("link-target")
        try Data("target".utf8).write(to: linkTarget)
        let validLink = directory.appendingPathComponent("valid-link")
        try FileManager.default.createSymbolicLink(at: validLink, withDestinationURL: linkTarget)
        let danglingLink = directory.appendingPathComponent("dangling-link")
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "does-not-exist")

        for collision in ["occupied-file", "occupied-dir", "valid-link", "dangling-link"] {
            XCTAssertThrowsError(try operations.createDirectory(named: collision, in: directory)) { error in
                guard case FileManagerError.destinationExists = error else {
                    return XCTFail("Expected destinationExists for \(collision), got \(error)")
                }
            }
        }
        XCTAssertThrowsError(try operations.createDirectory(named: "bad\0name", in: directory)) { error in
            guard case FileManagerError.invalidName = error else {
                return XCTFail("Expected invalidName for NUL name, got \(error)")
            }
        }

        XCTAssertEqual(try Data(contentsOf: existingFile), Data("preserve".utf8))
        XCTAssertTrue((try FileManager.default.attributesOfItem(atPath: existingDirectory.path)[.type] as? FileAttributeType) == .typeDirectory)
        var validInfo = stat()
        XCTAssertEqual(validLink.path.withCString { lstat($0, &validInfo) }, 0)
        XCTAssertEqual(validInfo.st_mode & S_IFMT, mode_t(S_IFLNK))
        var danglingInfo = stat()
        XCTAssertEqual(danglingLink.path.withCString { lstat($0, &danglingInfo) }, 0)
        XCTAssertEqual(danglingInfo.st_mode & S_IFMT, mode_t(S_IFLNK))
    }

    func testNewFileNameValidationAllowsDotfilesAndRejectsPathNames() throws {
        XCTAssertTrue(SafeFileOperations.isValidNewItemName(".env"))
        XCTAssertTrue(SafeFileOperations.isValidNewItemName("name with spaces.txt"))
        for invalid in ["", ".", "..", "folder/file", "folder\\file", "nul\0name"] {
            XCTAssertFalse(SafeFileOperations.isValidNewItemName(invalid), "Unexpectedly accepted: \(invalid)")
        }
    }

    func testNewFileCreationIsEmptyAndCollisionSafeForFilesDirectoriesAndSymlinks() throws {
        let directory = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let created = try operations.createFile(named: ".empty-note", in: directory)
        XCTAssertEqual(try Data(contentsOf: created), Data())

        let existingFile = directory.appendingPathComponent("occupied")
        try Data("preserve".utf8).write(to: existingFile)
        let existingDirectory = directory.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDirectory, withIntermediateDirectories: false)
        let linkTarget = directory.appendingPathComponent("link-target")
        try Data("target".utf8).write(to: linkTarget)
        let symbolicLink = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: linkTarget)

        for collision in ["occupied", "folder", "link"] {
            XCTAssertThrowsError(try operations.createFile(named: collision, in: directory)) { error in
                guard case FileManagerError.destinationExists = error else {
                    return XCTFail("Expected a destination collision, received \(error)")
                }
            }
        }
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("preserve".utf8))
        XCTAssertTrue((try FileManager.default.attributesOfItem(atPath: existingDirectory.path)[.type] as? FileAttributeType) == .typeDirectory)
        XCTAssertTrue((try FileManager.default.attributesOfItem(atPath: symbolicLink.path)[.type] as? FileAttributeType) == .typeSymbolicLink)
    }

    func testUndoNewFileRemovesExactUnchangedEmptyFile() throws {
        let directory = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let created = try operations.createFile(named: "undo-me", in: directory)

        try history.undo()

        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
    }

    func testUndoNewFileRefusesAfterFileWasEdited() throws {
        let directory = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let created = try operations.createFile(named: "keep-edited", in: directory)
        try Data("user content".utf8).write(to: created)

        XCTAssertThrowsError(try history.undo()) { error in
            guard case FileManagerError.itemChangedSinceOperation(let url) = error else {
                return XCTFail("Expected changed item refusal, received \(error)")
            }
            XCTAssertEqual(url, created)
        }
        XCTAssertEqual(try Data(contentsOf: created), Data("user content".utf8))
    }

    /// #213: in a folder opened through a link (`alias -> dest`), New File creates in the real
    /// folder, resolved once when the sheet opens. The link stays a link, and a link retargeted
    /// after that is refused rather than followed to another folder.
    @MainActor
    func testNewFileInAFolderOpenedThroughALinkCreatesInTheRealFolder() async throws {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: destination.path)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let panel = model.activePanel(for: .left)
        panel.navigate(to: alias)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.lastPathComponent, "alias")

        model.openNewFileSheet(in: panel, panelID: .left)
        XCTAssertTrue(model.showNewFileSheet, model.errorMessage ?? "")
        XCTAssertNil(model.createNewFile(named: "new.txt"))
        let created = destination.appendingPathComponent("new.txt")
        XCTAssertEqual(try Data(contentsOf: created), Data())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), destination.path)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["new.txt"])

        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])

        model.openNewFileSheet(in: panel, panelID: .left)
        XCTAssertTrue(model.showNewFileSheet, model.errorMessage ?? "")
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: other.path)
        XCTAssertNotNil(model.createNewFile(named: "late.txt"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])
    }

    @MainActor
    func testNewFileUsesCapturedTabAndDirectoryAfterActivePanelSwitch() async throws {
        let directory = try temporaryDirectory()
        let defaults = isolatedSessionDefaults()
        let model = AppModel(userDefaults: defaults)
        let leftPanel = model.activePanel(for: .left)
        leftPanel.navigate(to: directory)

        model.openNewFileSheet(in: leftPanel, panelID: .left)
        let target = try XCTUnwrap(model.newFileTarget)
        XCTAssertEqual(target.tabID, leftPanel.id)
        XCTAssertEqual(target.directory, directory.standardizedFileURL)
        model.activate(.right)

        XCTAssertNil(model.createNewFile(named: "captured.txt"))
        let created = directory.appendingPathComponent("captured.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))
        while leftPanel.isLoading { await Task.yield() }
        XCTAssertEqual(leftPanel.selectedEntries.map(\.url), [created])
        XCTAssertNil(model.newFileTarget)
        XCTAssertFalse(model.showNewFileSheet)
    }

    @MainActor
    func testNewFileTemporarilyRevealsOnlyCreatedDotfileAndUndoRemovesException() async throws {
        let directory = try temporaryDirectory()
        let unrelatedHidden = directory.appendingPathComponent(".unrelated")
        try Data("keep hidden".utf8).write(to: unrelatedHidden)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftPanel = model.activePanel(for: .left)
        let rightPanel = model.activePanel(for: .right)
        leftPanel.navigate(to: directory)
        rightPanel.navigate(to: directory)
        try await waitForPanel(leftPanel)
        try await waitForPanel(rightPanel)

        XCTAssertFalse(model.showHiddenLocalFiles)
        XCTAssertFalse(leftPanel.entries.contains { $0.url == unrelatedHidden })
        XCTAssertFalse(rightPanel.entries.contains { $0.url == unrelatedHidden })

        model.openNewFileSheet(in: leftPanel, panelID: .left)
        XCTAssertNil(model.createNewFile(named: ".empty-note"))
        let created = directory.appendingPathComponent(".empty-note")
        try await waitForPanel(leftPanel)

        XCTAssertTrue(leftPanel.entries.contains { $0.url == created })
        XCTAssertEqual(leftPanel.selectedEntries.map(\.url), [created])
        XCTAssertFalse(leftPanel.entries.contains { $0.url == unrelatedHidden })
        XCTAssertFalse(rightPanel.entries.contains { $0.url == created })
        XCTAssertFalse(leftPanel.showHiddenLocalFiles)
        XCTAssertFalse(rightPanel.showHiddenLocalFiles)
        XCTAssertFalse(model.showHiddenLocalFiles)

        model.refresh()
        try await waitForPanel(leftPanel)
        leftPanel.setSortOrder(for: .size)
        try await waitForPanel(leftPanel)
        XCTAssertTrue(leftPanel.entries.contains { $0.url == created })
        XCTAssertEqual(leftPanel.selectedEntries.map(\.url), [created])

        model.undo()
        try await waitForMutationToFinish(model)
        try await waitForPanel(leftPanel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        XCTAssertFalse(leftPanel.entries.contains { $0.url == created })
        XCTAssertFalse(leftPanel.entries.contains { $0.url == unrelatedHidden })
        XCTAssertFalse(model.showHiddenLocalFiles)
    }

    @MainActor
    func testNewFileDotfileRevealIsClearedAfterLeavingAndReturningToDirectory() async throws {
        let directory = try temporaryDirectory()
        let otherDirectory = try temporaryDirectory()
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let panel = model.activePanel(for: .left)
        panel.navigate(to: directory)
        try await waitForPanel(panel)

        model.openNewFileSheet(in: panel, panelID: .left)
        XCTAssertNil(model.createNewFile(named: ".created-note"))
        let created = directory.appendingPathComponent(".created-note")
        try await waitForPanel(panel)
        XCTAssertTrue(panel.entries.contains { $0.url == created })

        panel.navigate(to: otherDirectory)
        try await waitForPanel(panel)
        panel.navigate(to: directory)
        try await waitForPanel(panel)

        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))
        XCTAssertFalse(panel.entries.contains { $0.url == created })
        XCTAssertFalse(model.showHiddenLocalFiles)
    }

    @MainActor
    func testNewFileRefusesWhenCapturedTabNavigatesElsewhere() throws {
        let directory = try temporaryDirectory()
        let replacement = try temporaryDirectory()
        let defaults = isolatedSessionDefaults()
        let model = AppModel(userDefaults: defaults)
        let panel = model.activePanel(for: .left)
        panel.navigate(to: directory)
        model.openNewFileSheet(in: panel, panelID: .left)
        panel.navigate(to: replacement)

        XCTAssertNotNil(model.createNewFile(named: "must-not-appear.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("must-not-appear.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.appendingPathComponent("must-not-appear.txt").path))
        XCTAssertTrue(model.showNewFileSheet)
    }

    @MainActor
    func testNewFileDialogKeepsCollisionErrorOpenAndCancelCreatesNothing() async throws {
        let directory = try temporaryDirectory()
        let existing = directory.appendingPathComponent("already-there")
        try Data("preserve".utf8).write(to: existing)
        let existingHidden = directory.appendingPathComponent(".already-hidden")
        try Data("preserve hidden".utf8).write(to: existingHidden)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let panel = model.activePanel(for: .left)
        panel.navigate(to: directory)
        try await waitForPanel(panel)
        model.openNewFileSheet(in: panel, panelID: .left)

        XCTAssertNotNil(model.createNewFile(named: "already-there"))
        XCTAssertNotNil(model.createNewFile(named: ".already-hidden"))
        XCTAssertTrue(model.showNewFileSheet)
        XCTAssertEqual(try Data(contentsOf: existing), Data("preserve".utf8))
        XCTAssertEqual(try Data(contentsOf: existingHidden), Data("preserve hidden".utf8))
        XCTAssertFalse(panel.entries.contains { $0.url == existingHidden })
        model.cancelNewFileSheet()

        XCTAssertFalse(model.showNewFileSheet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("New File").path))
        XCTAssertFalse(model.showHiddenLocalFiles)
    }

    /// #241: a name collision keeps the New Folder sheet open and reports there, without an alert.
    @MainActor
    func testNewFolderCollisionKeepsSheetOpenWithMessageAndCreatesNothing() async throws {
        let directory = try temporaryDirectory()
        let existingFolder = directory.appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: existingFolder, withIntermediateDirectories: false)
        let inside = existingFolder.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: inside)
        let existingFile = directory.appendingPathComponent("notes")
        try Data("preserve".utf8).write(to: existingFile)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let panel = model.active
        panel.navigate(to: directory)
        try await waitForPanel(panel)
        model.openNewFolderSheet()
        XCTAssertTrue(model.showNewFolderSheet, model.errorMessage ?? "")
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()

        XCTAssertEqual(model.createNewFolder(named: "Reports"), L10n.string("folder.new.error.folderExists", "Reports"))
        XCTAssertTrue(model.showNewFolderSheet)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.createNewFolder(named: "notes"), L10n.string("folder.new.error.itemExists", "notes"))
        XCTAssertTrue(model.showNewFolderSheet)
        XCTAssertNil(model.errorMessage)
        for invalid in ["", "a/b", ".."] {
            XCTAssertEqual(model.createNewFolder(named: invalid), FileManagerError.invalidName.localizedDescription)
        }
        XCTAssertTrue(model.showNewFolderSheet)
        XCTAssertNil(model.errorMessage)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existingFolder.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: inside), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("preserve".utf8))

        XCTAssertNil(model.createNewFolder(named: "  Fresh  "))
        XCTAssertFalse(model.showNewFolderSheet)
        let fresh = directory.appendingPathComponent("Fresh", isDirectory: true)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["Fresh"])
    }

    func testNewFolderCollisionMessageNamesALinkAsAnItemWithoutFollowingIt() throws {
        let directory = try temporaryDirectory()
        let folder = directory.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let link = directory.appendingPathComponent("link-to-folder")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertEqual(AppModel.newFolderCollisionMessage(name: "folder", existing: folder),
                       L10n.string("folder.new.error.folderExists", "folder"))
        XCTAssertEqual(AppModel.newFolderCollisionMessage(name: "link-to-folder", existing: link),
                       L10n.string("folder.new.error.itemExists", "link-to-folder"))
    }

    func testNewFolderSheetValidationTrimsValidNamesAndRejectsInvalidNames() {
        XCTAssertEqual(NewFolderSheet.validatedName(for: "Reports"), "Reports")
        XCTAssertEqual(NewFolderSheet.validatedName(for: "  Trimmed Folder  "), "Trimmed Folder")
        XCTAssertEqual(NewFolderSheet.validatedName(for: ".hidden-folder"), ".hidden-folder")
        XCTAssertNil(NewFolderSheet.validationError(for: "Reports"))
        XCTAssertNil(NewFolderSheet.validationError(for: "  Trimmed Folder  "))

        for invalid in ["", "   ", "\n\t", ".", "..", "a/b", "a\\b", "bad\0name"] {
            XCTAssertNil(NewFolderSheet.validatedName(for: invalid), "Unexpectedly accepted: \(invalid)")
            XCTAssertNotNil(NewFolderSheet.validationError(for: invalid), "Expected validation error for: \(invalid)")
        }
    }

    @MainActor
    func testLoadAndSelectCreatedFileNormalizesTmpAndPrivateTmpSymlinkPaths() async throws {
        let folderName = "RC-SymlinkSelect-\(UUID().uuidString)"
        let privateRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
        let symlinkRoot = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: privateRoot) }

        // Panel opened via /tmp, newly created file reported via /private/tmp.
        let panelFromTmp = PanelModel(directory: symlinkRoot)
        try await waitForPanel(panelFromTmp)
        let privateCreatedFile = privateRoot.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: privateCreatedFile)
        panelFromTmp.loadAndSelectCreatedFile(at: privateCreatedFile)
        try await waitForPanel(panelFromTmp)
        XCTAssertEqual(panelFromTmp.selectedEntries.map(\.name), ["note.txt"])

        // Dotfile created via /private/tmp path is also temporarily revealed and selected when panel is on /tmp.
        let privateCreatedDotfile = privateRoot.appendingPathComponent(".secret-note")
        try Data("hidden".utf8).write(to: privateCreatedDotfile)
        panelFromTmp.loadAndSelectCreatedFile(at: privateCreatedDotfile)
        try await waitForPanel(panelFromTmp)
        XCTAssertEqual(panelFromTmp.selectedEntries.map(\.name), [".secret-note"])

        // Reverse direction: panel opened via /private/tmp, newly created folder reported via /tmp.
        let panelFromPrivateTmp = PanelModel(directory: privateRoot)
        try await waitForPanel(panelFromPrivateTmp)
        let createdFolder = privateRoot.appendingPathComponent("created-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: createdFolder, withIntermediateDirectories: false)
        let symlinkCreatedFolder = symlinkRoot.appendingPathComponent("created-folder", isDirectory: true)
        panelFromPrivateTmp.loadAndSelectCreatedFile(at: symlinkCreatedFolder)
        try await waitForPanel(panelFromPrivateTmp)
        XCTAssertEqual(panelFromPrivateTmp.selectedEntries.map(\.name), ["created-folder"])
    }
}
