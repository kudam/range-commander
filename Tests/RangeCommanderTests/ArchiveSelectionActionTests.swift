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
final class ArchiveSelectionActionTests: XCTestCase {
    func testSelectedFolderZIPAndTARPreserveStructureEmptyDirectoriesAndUndo() async throws {
        for format in [ArchiveFormat.zip, .tar] {
            let (root, _, destination) = try fixture()
            let source = root.appendingPathComponent("source")
            let folder = source.appendingPathComponent("parent/chosen")
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: false)
            try Data("inside".utf8).write(to: folder.appendingPathComponent("nested/file.txt"))
            try Data("outside".utf8).write(to: source.appendingPathComponent("parent/sibling.txt"))
            let archive = root.appendingPathComponent("folders.\(format.fileExtension)")
            _ = try await SystemArchiveService().createArchive([source.appendingPathComponent("parent")], format: format, destination: archive)
            let browser = ArchiveBrowserModel(archiveURL: archive)
            defer { browser.dismiss() }
            for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(browser.isLoading)
            XCTAssertNil(browser.errorMessage)
            browser.open(try XCTUnwrap(browser.items.first { $0.name == "parent" }))
            let members = try browser.extractionMembers(for: [try XCTUnwrap(browser.items.first { $0.name == "chosen" })])
            let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: members.map(\.path), destination: destination, sizes: members.map(\.size))
            XCTAssertEqual(plan.expectedBytes, 6)
            let history = OperationHistory()
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("parent/chosen/nested/file.txt")), Data("inside".utf8))
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("parent/chosen/empty").path, isDirectory: &isDirectory))
            XCTAssertTrue(isDirectory.boolValue)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("parent/sibling.txt").path))
            try history.undo()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    func testFolderCollisionCanRetargetWithoutMergingOrAcceptingChangedArchive() async throws {
        let (root, archive, destination) = try fixture()
        try zip(archive, members: [("folder/file.txt", "chosen", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["folder", "folder/file.txt"], destination: destination, sizes: [0, 6])
        let existing = destination.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
        XCTAssertThrowsError(try plan.validate())
        let newDestination = root.appendingPathComponent("new-target")
        try FileManager.default.createDirectory(at: newDestination, withIntermediateDirectories: false)
        let retry = try plan.retargeted(to: newDestination)
        XCTAssertEqual(retry.sourceIdentity, plan.sourceIdentity)
        XCTAssertEqual(retry.expectedBytes, 6)
        try await retry.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: newDestination.appendingPathComponent("folder/file.txt")), Data("chosen".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existing.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("keep.txt")), Data("keep".utf8))
        let handle = try FileHandle(forWritingTo: archive)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertThrowsError(try plan.retargeted(to: destination)) { XCTAssertEqual($0 as? ArchiveBrowserError, .sourceChanged) }
    }

    func testFolderCancellationDuringStagingAndPublicationLeavesNoOutputOrUndo() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("folder/a.txt", String(repeating: "A", count: 200_000), .file), ("folder/b.txt", "B", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["folder", "folder/a.txt", "folder/b.txt"], destination: destination)
        for duringStaging in [true, false] {
            let history = OperationHistory()
            do {
                try await plan.execute(using: SafeFileOperations(history: history), progress: { update in
                    if duringStaging ? (update.completedBytes ?? 0) > 0 : update.completed > 0 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
                XCTFail("Expected cancellation")
            } catch let error as LocalCopyExecutionFailure {
                XCTAssertTrue(error.wasCancellation)
                XCTAssertEqual(error.disposition, .clean)
            } catch { XCTAssertTrue(error is CancellationError || (error as? ArchiveServiceError) == .cancelled) }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            XCTAssertFalse(history.canUndo)
        }
    }

    func testSelectedFolderRejectsZIPLinksWithoutPartialPublication() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("folder/good.txt", "good", .file), ("folder/link", "../../outside", .symlink)])
        let browser = ArchiveBrowserModel(archiveURL: archive)
        defer { browser.dismiss() }
        for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        // Since #195 a ZIP with links is browsable; a selected folder with a link is still refused.
        XCTAssertNil(browser.errorMessage)
        XCTAssertThrowsError(try browser.extractionMembers(for: []))
        let folder = try XCTUnwrap(browser.items.first { $0.name == "folder" })
        XCTAssertThrowsError(try browser.extractionMembers(for: [folder])) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .unsupportedEntry("link"))
        }
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["folder", "folder/good.txt", "folder/link"], destination: destination)
        do {
            try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTFail("Links must also be rejected in staging")
        } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testAppUndoRemovesSelectedExtractionAndPreservesUnrelatedDestinationFile() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("docs/selected.txt", "chosen", .file), ("docs/unselected.txt", "leave behind", .file)])
        let unrelated = destination.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        let defaults = try! isolatedTestDefaults().defaults
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults)
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["docs/selected.txt"], destination: destination)
        try await plan.execute(using: model.operations, progress: { _ in })
        XCTAssertTrue(model.history.canUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("docs/selected.txt").path))
        model.undo() // Same action used by Edit > Undo and its keyboard shortcut.
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.history.canUndo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("docs").path))
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "keep")
    }

    func testAppUndoKeepsExtractionHistoryWhenExtractedFileWasEdited() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("docs/selected.txt", "chosen", .file)])
        let defaults = try! isolatedTestDefaults().defaults
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults)
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["docs/selected.txt"], destination: destination)
        try await plan.execute(using: model.operations, progress: { _ in })
        let extracted = destination.appendingPathComponent("docs/selected.txt")
        let description = model.history.nextDescription
        try Data("external edit".utf8).write(to: extracted)
        model.undo()
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.history.canUndo)
        XCTAssertEqual(model.history.nextDescription, description)
        XCTAssertEqual(model.history.items.count, 1)
        XCTAssertEqual(try String(contentsOf: extracted, encoding: .utf8), "external edit")
    }

    private func fixture() throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("archive-actions-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, root.appendingPathComponent("source.zip"), destination)
    }

    private func zip(_ url: URL, members: [(String, String, Entry.EntryType)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, text, type) in members {
            let bytes = Data(text.utf8)
            try archive.addEntry(with: path, type: type, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { offset, count in
                bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
            }
        }
    }

    func testSelectedNestedExtractionPreservesPathAndUndoWithoutExtractingSiblings() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("nested/selected.txt", "chosen", .file), ("nested/unselected.txt", "leave behind", .file), ("other.txt", "other", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["nested/selected.txt"], destination: destination)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty, "Preview must not write")
        let history = OperationHistory()
        try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("nested/selected.txt"), encoding: .utf8), "chosen")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("nested/unselected.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("other.txt").path))
        try history.undo()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testCollisionAndStaleSourceRejectWholeSelectionBeforeWriting() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("a.txt", "A", .file), ("nested/b.txt", "B", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["a.txt", "nested/b.txt"], destination: destination)
        let existing = destination.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: existing.appendingPathComponent("original.txt"))
        do {
            try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTFail("An existing parent is a collision, never a merge")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .destinationCollision("nested"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path))
        try FileManager.default.removeItem(at: existing)
        let handle = try FileHandle(forWritingTo: archive)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        do {
            try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTFail("A stale source requires a new preview")
        } catch let error as ArchiveBrowserError { XCTAssertEqual(error, .sourceChanged) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testUnsafePathsLinksAndSymlinkCollisionsCannotPublish() async throws {
        let (root, archive, destination) = try fixture()
        try zip(archive, members: [("link", "../outside", .symlink), ("safe.txt", "safe", .file)])
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: archive, paths: ["../outside"], destination: destination))
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: archive, paths: ["/outside"], destination: destination))
        let linkPlan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["link"], destination: destination)
        do {
            try await linkPlan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTFail("Selected links are unsupported")
        } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        try FileManager.default.createSymbolicLink(at: destination.appendingPathComponent("safe.txt"), withDestinationURL: root.appendingPathComponent("not-created"))
        XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: archive, paths: ["safe.txt"], destination: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("not-created").path))
    }

    func testCancellationRollsBackAndUndoPreservesExternalEdits() async throws {
        let (_, archive, destination) = try fixture()
        try zip(archive, members: [("a.txt", "A", .file), ("b.txt", "B", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["a.txt", "b.txt"], destination: destination)
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { update in
                // Staging now reports bytes too. Cancel only after publication so
                // this case continues to exercise rollback of a visible output.
                if update.completed > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            })
            XCTFail("Cancellation must roll back published entries")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(failure.message, CancellationError().localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertFalse(history.canUndo)
        // Cancellation affects the worker, not this XCTest task.
        try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
        let changed = destination.appendingPathComponent("a.txt")
        try Data("external edit".utf8).write(to: changed)
        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(try String(contentsOf: changed, encoding: .utf8), "external edit")
    }

    func testConfirmedDestinationReplacementIsRejectedByPublicationWorker() async throws {
        let (root, archive, destination) = try fixture()
        try zip(archive, members: [("a.txt", "A", .file)])
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["a.txt"], destination: destination)
        let source = root.appendingPathComponent("synthetic.txt")
        try Data("synthetic".utf8).write(to: source)
        let original = root.appendingPathComponent("original-destination")
        try FileManager.default.moveItem(at: destination, to: original)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let history = OperationHistory()
        do {
            try await SafeFileOperations(history: history).copyAsync([source], to: destination,
                expectedTargetIdentity: plan.destinationIdentity, progress: { _ in })
            XCTFail("The worker must reject a replaced confirmed destination")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(failure.message, FileManagerError.itemChangedSinceOperation(destination).localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertThrowsError(try plan.validate())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: original.path).isEmpty)
        XCTAssertFalse(history.canUndo)
    }

    func testTARGzipSelectedEntryUsesSamePathPreservingFlow() async throws {
        let (root, _, destination) = try fixture()
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("tar text".utf8).write(to: nested.appendingPathComponent("file.txt"))
        let archive = root.appendingPathComponent("source.tar.gz")
        _ = try await SystemArchiveService().createArchive([nested], format: .tarGz, destination: archive)
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["nested/file.txt"], destination: destination)
        try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("nested/file.txt"), encoding: .utf8), "tar text")
    }
}
