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
    func testFavoriteFoldersPersistNormalizedPathsAndDeduplicate() throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let nonNormalized = folder.appendingPathComponent("child").appendingPathComponent("..")
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)

        let favorites = FavoriteFolders(defaults: defaults)
        XCTAssertTrue(favorites.add(folder))
        XCTAssertFalse(favorites.add(nonNormalized))
        XCTAssertTrue(favorites.add(other))

        let restored = FavoriteFolders(defaults: defaults)
        XCTAssertEqual(restored.folders.map(\.path), [folder.standardizedFileURL.path, other.standardizedFileURL.path])
        XCTAssertEqual(restored.folders.first?.name, "Projects")

        if let favorite = restored.folders.first {
            restored.remove(favorite)
        }
        XCTAssertEqual(FavoriteFolders(defaults: defaults).folders.map(\.path), [other.standardizedFileURL.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testFavoriteFoldersRejectRemoteURLsAndRemotePanelCannotAddCurrent() throws {
        let defaults = isolatedSessionDefaults()
        let favorites = FavoriteFolders(defaults: defaults)
        let ftpURL = try XCTUnwrap(URL(string: "ftp://example.test/folder"))
        XCTAssertFalse(favorites.add(ftpURL))

        let model = AppModel(userDefaults: defaults)
        let mount = try temporaryDirectory()
        model.leftPanel.attachRemoteReadOnly(at: mount, label: "SMB")
        model.addFavorite(for: .left)
        XCTAssertTrue(favorites.folders.isEmpty)
        XCTAssertTrue(FavoriteFolders(defaults: defaults).folders.isEmpty)
    }

    func testOpeningFavoriteInRightPanelPreservesLeftPanelState() async throws {
        let defaults = isolatedSessionDefaults()
        let leftDirectory = try temporaryDirectory()
        let rightDirectory = try temporaryDirectory()
        let targetDirectory = try temporaryDirectory()
        let leftFile = leftDirectory.appendingPathComponent("keep.txt")
        FileManager.default.createFile(atPath: leftFile.path, contents: Data("keep".utf8))

        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: leftDirectory)
        model.rightPanel.navigate(to: rightDirectory)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: leftFile).id]
        let leftHistoryBefore = model.leftPanel.canGoBack

        let favorite = FavoriteFolder(url: targetDirectory.standardizedFileURL)
        model.activePanel = .left
        model.openFavorite(favorite, in: .right)
        try await waitForPanel(model.rightPanel)

        XCTAssertEqual(model.activePanel, .right)
        XCTAssertEqual(model.rightPanel.directory, targetDirectory.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.directory, leftDirectory.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.selection, [try FileEntry(url: leftFile).id])
        XCTAssertEqual(model.leftPanel.canGoBack, leftHistoryBefore)
        XCTAssertTrue(model.rightPanel.canGoBack)
    }

    func testMissingFavoriteRestoresPanelAndShowsLocalizedFailure() async throws {
        let defaults = isolatedSessionDefaults()
        let original = try temporaryDirectory()
        let target = try temporaryDirectory()
        let existingFile = original.appendingPathComponent("keep.txt")
        FileManager.default.createFile(atPath: existingFile.path, contents: Data("keep".utf8))
        let model = AppModel(userDefaults: defaults)
        model.rightPanel.navigate(to: original)
        try await waitForPanel(model.rightPanel)
        model.rightPanel.selection = [try FileEntry(url: existingFile).id]
        let selectionBeforeOpen = model.rightPanel.selection
        let historyBeforeOpen = model.rightPanel.canGoBack
        let favorite = FavoriteFolder(url: target.standardizedFileURL)
        try FileManager.default.removeItem(at: target)

        model.openFavorite(favorite, in: .right)
        try await waitForPanel(model.rightPanel)

        XCTAssertEqual(model.activePanel, .right)
        XCTAssertEqual(model.rightPanel.directory, original.standardizedFileURL)
        XCTAssertEqual(model.rightPanel.canGoBack, historyBeforeOpen)
        XCTAssertEqual(model.rightPanel.selection, selectionBeforeOpen)
        XCTAssertTrue(model.rightPanel.loadError?.contains(target.path) == true)
        XCTAssertFalse(model.rightPanel.isRemoteReadOnly)
    }
}
