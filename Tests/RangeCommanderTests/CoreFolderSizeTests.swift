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
    func testFolderSizeCountsHiddenFilesAndPackageContentsButDoesNotFollowSymlinks() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        let package = root.appendingPathComponent("Archive.app", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: root.appendingPathComponent(".hidden"))
        try Data([4, 5]).write(to: nested.appendingPathComponent("inside.txt"))
        try Data([6, 7, 8, 9]).write(to: package.appendingPathComponent("Contents"))
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
        try Data(repeating: 1, count: 100).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("external-link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("cycle"), withDestinationURL: root)

        let result = FolderSizeService().scan(root: root)
        guard case .completed(let progress) = result else { return XCTFail("Expected a complete scan") }
        XCTAssertEqual(progress.logicalBytes, 9)
        XCTAssertEqual(progress.files, 3)
        XCTAssertEqual(progress.directories, 3, "The selected root and package contents are included")
        XCTAssertEqual(progress.scannedItems, 7, "Symlink entries are considered but their targets are not traversed")
        XCTAssertFalse(FolderSizeService.isRealDirectory(root.appendingPathComponent("cycle")))
    }

    func testFolderSizeReportsPartialTotalsForInjectedEnumerationFailure() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let accessible = root.appendingPathComponent("readable.txt")
        let denied = root.appendingPathComponent("private", isDirectory: true)
        let iterator = ArrayFolderSizeIterator([
            .regularFile(accessible, 7),
            .failure(denied)
        ])
        let result = FolderSizeService(progressInterval: 0, progressItemInterval: 1)
            .scan(root: root, iterator: iterator)

        guard case .partial(let progress) = result else { return XCTFail("Expected a partial result") }
        XCTAssertEqual(progress.logicalBytes, 7)
        XCTAssertEqual(progress.files, 1)
        XCTAssertEqual(progress.directories, 1)
        XCTAssertEqual(progress.skippedItems, 1)
        XCTAssertEqual(progress.representativeErrorPath, denied.path)
        XCTAssertEqual(progress.scannedItems, 2)
    }

    func testFolderSizeCancellationReturnsCurrentPartialTotals() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let iterator = ArrayFolderSizeIterator([
            .regularFile(root.appendingPathComponent("first"), 3),
            .regularFile(root.appendingPathComponent("second"), 8)
        ])
        var checks = 0
        let result = FolderSizeService(progressInterval: 0, progressItemInterval: 1).scan(
            root: root,
            iterator: iterator,
            isCancelled: { checks += 1; return checks >= 4 }
        )
        guard case .cancelled(let progress) = result else { return XCTFail("Expected cancellation") }
        XCTAssertEqual(progress.logicalBytes, 3)
        XCTAssertEqual(progress.files, 1)
        XCTAssertEqual(progress.scannedItems, 1)
    }

    func testFolderSizeRejectsSymlinkRoot() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let link = root.deletingLastPathComponent().appendingPathComponent("folder-size-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertFalse(FolderSizeService.isRealDirectory(link))
    }

    func testFolderSizeEligibilityRequiresOneRealDirectoryAndFilesystemCapability() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("selected", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("file".utf8).write(to: file)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        let directoryEntry = try FileEntry(url: directory)
        let fileEntry = try FileEntry(url: file)

        model.leftPanel.selection = [directoryEntry.id]
        XCTAssertTrue(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem))
        XCTAssertFalse(model.canStartFolderSize(in: model.leftPanel, capability: .unavailable))

        model.leftPanel.selection = [fileEntry.id]
        XCTAssertFalse(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem))

        model.leftPanel.selection = [directoryEntry.id, fileEntry.id]
        XCTAssertFalse(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem))

        model.leftPanel.selection = []
        model.leftPanel.setParentRowSelected(true)
        XCTAssertFalse(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem))
    }
}
