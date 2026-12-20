import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

@MainActor
final class CopyConflictTests: XCTestCase {
    private func fixture() throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCCopyConflict-\(UUID())")
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, source, target)
    }
    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func assertCleanCancellation(_ failure: LocalCopyExecutionFailure,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(failure.wasCancellation, file: file, line: line)
        XCTAssertEqual(failure.disposition, .clean, file: file, line: line)
        XCTAssertTrue(failure.affectedPaths.isEmpty, file: file, line: line)
    }

    private func assertCleanNonCancellation(_ failure: LocalCopyExecutionFailure,
                                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(failure.wasCancellation, file: file, line: line)
        XCTAssertEqual(failure.disposition, .clean, file: file, line: line)
        XCTAssertTrue(failure.affectedPaths.isEmpty, file: file, line: line)
    }

    func testCopyAsRenamedFilePreservesSourceAndUndoRemovesExactTarget() async throws {
        let (_, source, target) = try fixture()
        let original = source.appendingPathComponent("original.txt")
        try write("content", original)
        let plan = try CopyAsPlan(sources: [original], targetDirectory: target, destinationName: "renamed.txt")
        XCTAssertEqual(plan.destinations, [target.appendingPathComponent("renamed.txt")])
        let history = OperationHistory()
        try await SafeFileOperations(history: history).copyAsync(plan.sources, to: plan.targetDirectory,
            destinationName: plan.destinationName, progress: { _ in }) { _, _ in .init(choice: .cancel) }
        XCTAssertEqual(try read(original), "content")
        XCTAssertEqual(try read(plan.destinations[0]), "content")
        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.destinations[0].path))
        XCTAssertEqual(try read(original), "content")
    }

    func testCopyAsKeepBothUsesEditedName() async throws {
        let (_, source, target) = try fixture()
        let original = source.appendingPathComponent("original.txt")
        try write("new", original)
        try write("old", target.appendingPathComponent("edited.md"))
        try await SafeFileOperations(history: OperationHistory()).copyAsync([original], to: target,
            destinationName: "edited.md", progress: { _ in }) { _, destination in
                XCTAssertEqual(destination.lastPathComponent, "edited.md")
                return .init(choice: .keepBoth)
            }
        XCTAssertEqual(try read(target.appendingPathComponent("edited (2).md")), "new")
        XCTAssertEqual(try read(target.appendingPathComponent("edited.md")), "old")
        XCTAssertEqual(try read(original), "new")
    }

    func testCopyAsReplaceAndUndoRestoreEditedDestination() async throws {
        let (_, source, target) = try fixture()
        let original = source.appendingPathComponent("original.txt")
        let destination = target.appendingPathComponent("edited.txt")
        try write("new", original)
        try write("old", destination)
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyAsync([original], to: target,
            destinationName: "edited.txt", progress: { _ in }) { _, targetURL in
                XCTAssertEqual(targetURL.resolvingSymlinksInPath().standardizedFileURL,
                               destination.resolvingSymlinksInPath().standardizedFileURL)
                return .init(choice: .replace)
            }
        XCTAssertEqual(try read(destination), "new")
        XCTAssertEqual(try read(original), "new")
        try history.undo()
        XCTAssertEqual(try read(destination), "old")
        XCTAssertEqual(try read(original), "new")
    }

    func testCopyAsConflictCancelLeavesBothItemsAndNoUndo() async throws {
        let (_, source, target) = try fixture()
        let original = source.appendingPathComponent("original.txt")
        let destination = target.appendingPathComponent("edited.txt")
        try write("new", original)
        try write("old", destination)
        let history = OperationHistory()
        do {
            try await SafeFileOperations(history: history).copyAsync([original], to: target,
                destinationName: "edited.txt", progress: { _ in }) { _, _ in .init(choice: .cancel) }
            XCTFail("Expected cancellation")
        } catch let failure as LocalCopyExecutionFailure {
            assertCleanCancellation(failure)
        }
        XCTAssertEqual(try read(original), "new")
        XCTAssertEqual(try read(destination), "old")
        XCTAssertFalse(history.canUndo)
    }

    func testCopyAsRenamedFolderAndCancellationRollback() async throws {
        let (_, source, target) = try fixture()
        let folder = source.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("child", folder.appendingPathComponent("child.txt"))
        let history = OperationHistory()
        do {
            try await SafeFileOperations(history: history).copyAsync([folder], to: target,
                destinationName: "renamed", progress: { _ in withUnsafeCurrentTask { $0?.cancel() } }) { _, _ in .init(choice: .cancel) }
            XCTFail("Expected cancellation")
        } catch let failure as LocalCopyExecutionFailure {
            assertCleanCancellation(failure)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("renamed").path))
        XCTAssertEqual(try read(folder.appendingPathComponent("child.txt")), "child")
        XCTAssertFalse(history.canUndo)
        try await SafeFileOperations(history: history).copyAsync([folder], to: target,
            destinationName: "renamed", progress: { _ in }) { _, _ in .init(choice: .cancel) }
        XCTAssertEqual(try read(target.appendingPathComponent("renamed/child.txt")), "child")
    }

    func testCopyAsPlanPreservesBatchNamesAndRejectsBatchRename() throws {
        let (_, source, target) = try fixture()
        let urls = ["a.txt", "b.txt"].map { source.appendingPathComponent($0) }
        for url in urls { try write("content", url) }
        let plan = try CopyAsPlan(sources: urls, targetDirectory: target)
        XCTAssertEqual(plan.destinations, ["a.txt", "b.txt"].map { target.appendingPathComponent($0) })
        XCTAssertThrowsError(try CopyAsPlan(sources: urls, targetDirectory: target, destinationName: "batch"))
        let request = QueuedFileOperation(kind: .copy, sources: [urls[0]], targetDirectory: target,
                                         destinationName: "queued.txt", isCopyAs: true)
        XCTAssertEqual(request.destinationName, "queued.txt")
        XCTAssertTrue(request.isCopyAs)
        let ordinary = QueuedFileOperation(kind: .copy, sources: urls, targetDirectory: target)
        XCTAssertNil(ordinary.destinationName)
        XCTAssertFalse(ordinary.isCopyAs)
    }

    func testDuplicateItemNamingUsesCopySuffixAndNumbersCollisions() {
        XCTAssertEqual(
            DuplicateItemNaming.proposedName(
                for: "report.txt", isDirectory: false,
                existingNames: ["report.txt", "report copy.txt", "report copy 2.txt"]
            ),
            "report copy 3.txt"
        )
        XCTAssertEqual(
            DuplicateItemNaming.proposedName(
                for: "Photos.2026", isDirectory: true,
                existingNames: ["Photos.2026"]
            ),
            "Photos.2026 copy"
        )
        XCTAssertEqual(
            DuplicateItemNaming.proposedName(for: ".zshrc", isDirectory: false, existingNames: []),
            ".zshrc copy"
        )
    }

    func testDuplicateItemRequestCapturesSiblingTargetAndRejectsUnsupportedSelection() throws {
        let (_, sourceDirectory, laterDirectory) = try fixture()
        let source = sourceDirectory.appendingPathComponent("report.txt")
        let other = sourceDirectory.appendingPathComponent("notes.txt")
        let folder = sourceDirectory.appendingPathComponent("Photos.2026", isDirectory: true)
        let link = sourceDirectory.appendingPathComponent("report link")
        try write("report", source)
        try write("notes", other)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let report = try FileEntry(url: source)
        let notes = try FileEntry(url: other)
        let folderEntry = try FileEntry(url: folder)
        let linkEntry = try FileEntry(url: link)

        let request = try XCTUnwrap(DuplicateItemRequest(
            entries: [report], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: false, isBrowsingArchive: false
        ))
        XCTAssertEqual(request.sourceURL, source.standardizedFileURL)
        XCTAssertEqual(request.targetDirectory, sourceDirectory.standardizedFileURL)
        XCTAssertEqual(request.proposedName, "report copy.txt")

        // A later panel navigation cannot change the target already captured for the prompt.
        let currentPanelDirectory = laterDirectory
        XCTAssertEqual(request.targetDirectory, sourceDirectory.standardizedFileURL)
        XCTAssertNotEqual(request.targetDirectory, currentPanelDirectory.standardizedFileURL)
        XCTAssertEqual(try request.copyPlan(destinationName: "report final.txt").targetDirectory,
                       sourceDirectory.standardizedFileURL)

        let folderRequest = try XCTUnwrap(DuplicateItemRequest(
            entries: [folderEntry], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: false, isBrowsingArchive: false
        ))
        XCTAssertEqual(folderRequest.proposedName, "Photos.2026 copy")

        XCTAssertNil(DuplicateItemRequest(
            entries: [report, notes], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: false, isBrowsingArchive: false
        ))
        XCTAssertNil(DuplicateItemRequest(
            entries: [report], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: true, isBrowsingArchive: false
        ))
        XCTAssertNil(DuplicateItemRequest(
            entries: [report], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: false, isBrowsingArchive: true
        ))
        XCTAssertNil(DuplicateItemRequest(
            entries: [linkEntry], sourceDirectory: sourceDirectory,
            isRemoteReadOnly: false, isBrowsingArchive: false
        ))
    }

    func testCopyAsRejectsSameNestedSymlinkAndRemoteDestinations() throws {
        let (root, source, target) = try fixture()
        let folder = source.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
        XCTAssertThrowsError(try CopyAsPlan(sources: [folder], targetDirectory: source))
        XCTAssertThrowsError(try CopyAsPlan(sources: [folder], targetDirectory: nested, destinationName: "copy"))
        XCTAssertThrowsError(try CopyAsPlan(sources: [folder], targetDirectory: link, destinationName: "copy"))
        let remote = try XCTUnwrap(URL(string: "sftp://example.com/folder"))
        XCTAssertThrowsError(try CopyAsPlan(sources: [remote], targetDirectory: target))
        XCTAssertThrowsError(try CopyAsPlan(sources: [folder], targetDirectory: remote))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testCopyAsSymlinkIntoSourceIsRejectedBeforeWriting() async throws {
        let (root, source, _) = try fixture()
        let folder = source.appendingPathComponent("folder")
        let nested = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("original.txt")
        try write("unchanged", original)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
        let history = OperationHistory()
        XCTAssertThrowsError(try CopyAsPlan(sources: [folder], targetDirectory: link, destinationName: "copy")) { error in
            guard let fileError = error as? FileManagerError,
                  case .unsafeDestination = fileError else {
                return XCTFail("Expected a typed unsafe-destination validation error, got \(error)")
            }
        }
        do {
            try await SafeFileOperations(history: history).copyAsync([folder], to: link,
                destinationName: "copy", progress: { _ in }) { _, _ in .init(choice: .replace) }
            XCTFail("Expected rejection before copying into the source through a symlink")
        } catch let failure as LocalCopyExecutionFailure {
            assertCleanNonCancellation(failure)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: nested.path), [])
        XCTAssertEqual(try read(original), "unchanged")
        XCTAssertFalse(history.canUndo)
    }

    func testCopyAsRejectsInvalidNamesBeforeWriting() async throws {
        let (_, source, target) = try fixture()
        let original = source.appendingPathComponent("original.txt")
        try write("content", original)
        for name in ["", ".", "..", "../escape", "sub/name", "back\\slash", "null\0name"] {
            XCTAssertThrowsError(try CopyAsPlan(sources: [original], targetDirectory: target,
                                                 destinationName: name)) { error in
                guard let fileError = error as? FileManagerError,
                      case .invalidName = fileError else {
                    return XCTFail("Expected a typed invalid-name validation error, got \(error)")
                }
            }
            do {
                try await SafeFileOperations(history: OperationHistory()).copyAsync([original], to: target,
                    destinationName: name, progress: { _ in }) { _, _ in .init(choice: .cancel) }
                XCTFail("Expected invalid name rejection")
            } catch let failure as LocalCopyExecutionFailure {
                assertCleanNonCancellation(failure)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertEqual(try read(original), "content")
    }

    func testSkipBatchLeavesOriginalsAndCreatesNoUndo() async throws {
        let (_, source, target) = try fixture()
        let history = OperationHistory(), counter = ConflictCounter()
        let urls = ["a.txt", "b.txt"].map { source.appendingPathComponent($0) }
        for url in urls { try write("new", url); try write("old", target.appendingPathComponent(url.lastPathComponent)) }
        try await SafeFileOperations(history: history).copyAsync(urls, to: target, progress: { _ in }) { _, _ in
            await counter.choose(.skip, all: true)
        }
        let count = await counter.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(history.canUndo)
        for url in urls { XCTAssertEqual(try read(target.appendingPathComponent(url.lastPathComponent)), "old") }
    }

    func testKeepBothUsesAvailableNameAndUndoPreservesOriginal() async throws {
        let (_, source, target) = try fixture()
        let url = source.appendingPathComponent("report.txt"), existing = target.appendingPathComponent("report.txt")
        try write("new", url); try write("old", existing)
        try write("occupied", target.appendingPathComponent("report (2).txt"))
        let history = OperationHistory()
        try await SafeFileOperations(history: history).copyAsync([url], to: target, progress: { _ in }) { _, _ in
            CopyConflictDecision(choice: .keepBoth)
        }
        XCTAssertEqual(try read(target.appendingPathComponent("report (3).txt")), "new")
        try history.undo()
        XCTAssertEqual(try read(existing), "old")
        XCTAssertEqual(try read(target.appendingPathComponent("report (2).txt")), "occupied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("report (3).txt").path))
    }

    func testReplaceCanUndoOriginalContents() async throws {
        let (_, source, target) = try fixture()
        let url = source.appendingPathComponent("report.txt"), existing = target.appendingPathComponent("report.txt")
        try write("new", url); try write("old", existing)
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyAsync([url], to: target, progress: { _ in }) { _, _ in
            CopyConflictDecision(choice: .replace)
        }
        XCTAssertEqual(try read(existing), "new")
        try history.undo()
        XCTAssertEqual(try read(existing), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["report.txt"])
    }

    func testReplaceFolderWithNestedOriginalCanUndoImmediately() async throws {
        let (_, source, target) = try fixture()
        let package = source.appendingPathComponent("package"), existing = target.appendingPathComponent("package")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existing.appendingPathComponent("legacy"), withIntermediateDirectories: true)
        try write("new", package.appendingPathComponent("new.txt"))
        try write("12345678", existing.appendingPathComponent("legacy/old.txt"))
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyAsync([package], to: target, progress: { _ in }) { _, _ in CopyConflictDecision(choice: .replace) }
        try history.undo()
        XCTAssertEqual(try read(existing.appendingPathComponent("legacy/old.txt")), "12345678")
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing.appendingPathComponent("new.txt").path))
    }

    func testCancelAfterReplaceRollsBackWholeBatch() async throws {
        let (_, source, target) = try fixture()
        let urls = ["a.txt", "b.txt"].map { source.appendingPathComponent($0) }
        for url in urls { try write("new", url); try write("old", target.appendingPathComponent(url.lastPathComponent)) }
        let history = OperationHistory()
        do {
            try await SafeFileOperations(history: history).copyAsync(urls, to: target, progress: { _ in }) { source, _ in
                CopyConflictDecision(choice: source.lastPathComponent == "a.txt" ? .replace : .cancel)
            }
            XCTFail("Expected cancellation")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
        }
        XCTAssertFalse(history.canUndo)
        for url in urls { XCTAssertEqual(try read(target.appendingPathComponent(url.lastPathComponent)), "old") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).count, 2)
    }

    func testChangedDestinationWhilePromptingBlocksReplacement() async throws {
        let (_, source, target) = try fixture()
        let url = source.appendingPathComponent("report.txt"), existing = target.appendingPathComponent("report.txt")
        try write("new", url); try write("old", existing)
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync([url], to: target, progress: { _ in }) { _, destination in
                try? Data("external edit".utf8).write(to: destination)
                return CopyConflictDecision(choice: .replace)
            }
            XCTFail("Expected stale authorization rejection")
        } catch {}
        XCTAssertEqual(try read(existing), "external edit")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["report.txt"])
    }

    func testUndoRefusesChangedReplacement() async throws {
        let (_, source, target) = try fixture()
        let url = source.appendingPathComponent("report.txt"), existing = target.appendingPathComponent("report.txt")
        try write("new", url); try write("old", existing)
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyAsync([url], to: target, progress: { _ in }) { _, _ in CopyConflictDecision(choice: .replace) }
        try write("user edit", existing)
        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(try read(existing), "user edit")
        XCTAssertTrue(history.canUndo)
    }
}
