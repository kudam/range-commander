import Foundation
import XCTest
@testable import RangeCommander

final class ArchiveServiceTests: XCTestCase {
    func testArchiveCreationDefaultNameUsesSingleSelectionBasenameOrLocalizedMultiName() {
        let single = [URL(fileURLWithPath: "/tmp/Quarterly.report.pdf")]
        XCTAssertEqual(ArchiveCreationNaming.defaultName(for: single, format: .zip), "Quarterly.report.pdf.zip")
        XCTAssertEqual(ArchiveCreationNaming.defaultName(for: single, format: .tarGz), "Quarterly.report.pdf.tar.gz")

        let multiple = [single[0], URL(fileURLWithPath: "/tmp/notes.txt")]
        XCTAssertEqual(
            ArchiveCreationNaming.defaultName(for: multiple, format: .zip),
            L10n.string("archive.create.defaultName") + ".zip"
        )
    }

    func testArchiveSavePanelFormatSelectionMapsTarGzAndKeepsCompoundExtension() {
        XCTAssertEqual(ArchiveCreationNaming.format(forAccessoryIndex: 0), .zip)
        XCTAssertEqual(ArchiveCreationNaming.format(forAccessoryIndex: 1), .tar)
        XCTAssertEqual(ArchiveCreationNaming.format(forAccessoryIndex: 2), .tarGz)
        XCTAssertEqual(ArchiveCreationNaming.format(forAccessoryIndex: 3), .tarXz)
        XCTAssertEqual(ArchiveCreationNaming.format(forAccessoryIndex: 4), .sevenZip)
        XCTAssertNil(ArchiveCreationNaming.format(forAccessoryIndex: -1))
        XCTAssertNil(ArchiveCreationNaming.format(forAccessoryIndex: 5))

        let selected = URL(fileURLWithPath: "/tmp/Quarterly.report.pdf.tar.gz")
        XCTAssertEqual(
            ArchiveCreationNaming.destinationURL(selected, matching: .tarGz).lastPathComponent,
            "Quarterly.report.pdf.tar.gz"
        )
        XCTAssertEqual(
            ArchiveCreationNaming.destinationURL(selected, matching: .zip).lastPathComponent,
            "Quarterly.report.pdf.zip"
        )
    }

    func testArchiveSavePanelValidationRejectsExistingDestinationWithoutReplacingIt() throws {
        let root = try temporaryDirectory()
        let existing = root.appendingPathComponent("keep.zip")
        let original = Data("keep this file".utf8)
        FileManager.default.createFile(atPath: existing.path, contents: original)

        XCTAssertThrowsError(try ArchiveCreationNaming.validateDestination(existing, matching: .zip)) { error in
            XCTAssertEqual((error as NSError).code, NSFileWriteFileExistsError)
            XCTAssertTrue(error.localizedDescription.contains("keep.zip"))
        }
        XCTAssertEqual(FileManager.default.contents(atPath: existing.path), original)
        XCTAssertNoThrow(try ArchiveCreationNaming.validateDestination(root.appendingPathComponent("new.zip"), matching: .zip))
    }

    func testRejectsAbsoluteAndTraversalEntries() {
        XCTAssertThrowsError(try SystemArchiveService.validateEntryPath("../escape.txt"))
        XCTAssertThrowsError(try SystemArchiveService.validateEntryPath("/tmp/escape.txt"))
        XCTAssertThrowsError(try SystemArchiveService.validateEntryPath("folder/../../escape.txt"))
        XCTAssertNoThrow(try SystemArchiveService.validateEntryPath("folder/file.txt"))
    }

    func testCreatesAndExtractsZipWithoutShell() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))
        let service = SystemArchiveService()

        _ = try await service.createArchive([source], format: .zip, destination: archive)
        _ = try await service.extractArchive(archive, to: destination)

        XCTAssertEqual(FileManager.default.contents(atPath: destination.appendingPathComponent("note.txt").path), Data("hello".utf8))
    }

    func testCreatingArchiveDoesNotOverwriteExistingDestination() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))
        FileManager.default.createFile(atPath: archive.path, contents: Data("keep".utf8))

        do {
            _ = try await SystemArchiveService().createArchive([source], format: .zip, destination: archive)
            XCTFail("Expected a destination collision")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .destinationCollision("note.zip"))
        }
        XCTAssertEqual(FileManager.default.contents(atPath: archive.path), Data("keep".utf8))
    }

    func testCreatesAndExtractsTarVariants() async throws {
        for format in [ArchiveFormat.tar, .tarGz] {
            let root = try temporaryDirectory()
            let source = root.appendingPathComponent("note.txt")
            let archive = root.appendingPathComponent("note.\(format.fileExtension)")
            let destination = root.appendingPathComponent("out", isDirectory: true)
            FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

            let service = SystemArchiveService()
            _ = try await service.createArchive([source], format: format, destination: archive)
            _ = try await service.extractArchive(archive, to: destination)

            XCTAssertEqual(FileManager.default.contents(atPath: destination.appendingPathComponent("note.txt").path), Data("hello".utf8))
        }
    }

    func testExtractionPreflightsCollisionsWithoutPartialOutput() async throws {
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("a.txt")
        let second = root.appendingPathComponent("b.txt")
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: first.path, contents: Data("a".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("b".utf8))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let existing = destination.appendingPathComponent("b.txt")
        FileManager.default.createFile(atPath: existing.path, contents: Data("original".utf8))

        let service = SystemArchiveService()
        _ = try await service.createArchive([first, second], format: .zip, destination: archive)

        do {
            _ = try await service.extractArchive(archive, to: destination)
            XCTFail("Expected a preflight collision")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .destinationCollision("b.txt"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path))
        XCTAssertEqual(FileManager.default.contents(atPath: existing.path), Data("original".utf8))
    }

    func testExtractionDetectsFormatByContentInsteadOfExtension() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("archive.rar")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "archive.rar", entries: [
            ("note.txt", Data("detected from content".utf8))
        ])
        _ = try await SystemArchiveService().extractArchive(archive, to: destination)
        XCTAssertEqual(
            FileManager.default.contents(atPath: destination.appendingPathComponent("note.txt").path),
            Data("detected from content".utf8)
        )
    }

    /// Links are archived since #195; a special file still stops the archive.
    func testCreateRejectsSpecialFileAndRemovesSiblingTemporaryArchive() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let service = SystemArchiveService()

        do {
            _ = try await service.createArchive([source, pipe], format: .zip, destination: archive)
            XCTFail("Expected special source rejection")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .unsupportedSource(pipe.path))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(try archiveArtifacts(in: root).isEmpty)
    }

    func testCreateCancellationBeforeWritingPublishesNothing() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        let service = SystemArchiveService()
        let cancellation = CancellationBox()
        let task = Task {
            try await service.createArchive([source], format: .zip, destination: archive) { progress in
                if progress.completedItems == 0, progress.totalItems != nil {
                    cancellation.cancel?()
                }
            }
        }
        cancellation.cancel = { task.cancel() }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(try archiveArtifacts(in: root).isEmpty)
    }

    func testArchiveProgressUsesIndeterminateAndKnownTotalsPerOperation() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))
        let recorder = ArchiveProgressRecorder()
        let service = SystemArchiveService()
        let progressHandler: ArchiveProgressHandler = { progress in
            recorder.append(progress)
        }

        _ = try await service.createArchive(
            [source],
            format: .zip,
            destination: archive,
            progress: progressHandler
        )
        XCTAssertEqual(recorder.values.first?.totalItems, 1)
        XCTAssertEqual(recorder.values.last?.completedItems, 1)

        recorder.removeAll()
        _ = try await service.extractArchive(
            archive,
            to: destination,
            progress: progressHandler
        )
        XCTAssertEqual(recorder.values.first?.totalItems, nil)
        XCTAssertTrue(recorder.values.contains { $0.totalItems == 1 && $0.completedItems == 0 })
        XCTAssertEqual(recorder.values.last?.completedItems, 1)
    }

    func testCreateCancellationAfterPublishRollsBackBeforeReturning() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))
        let cancellation = CancellationBox()
        let moveItem: ArchiveMoveOperation = { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            if target == archive {
                cancellation.cancel?()
            }
        }
        let service = SystemArchiveService(moveItem: moveItem)
        let task = Task {
            try await service.createArchive([source], format: .zip, destination: archive)
        }
        cancellation.cancel = { task.cancel() }

        do {
            _ = try await task.value
            XCTFail("Expected cancellation after publish")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(try archiveArtifacts(in: root).isEmpty)
    }

    func testCreateWriterFailureReportsTemporaryArchiveCleanupFailure() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        // A special file makes the writer fail (a link was used before #195 archived links).
        let pipe = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let removeItem: ArchiveRemoveOperation = { _ in
            throw NSError(domain: "RangeCommanderTests", code: 1)
        }
        let service = SystemArchiveService(removeItem: removeItem)
        do {
            _ = try await service.createArchive([source, pipe], format: .zip, destination: archive)
            XCTFail("Expected cleanup failure")
        } catch let error as ArchiveServiceError {
            guard case .cleanupFailed(let path) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(path.lastPathComponent.hasPrefix(".range-commander-archive-"))
        }
    }

    func testExtractionCancellationDuringCommitRollsBackMovedItems() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "pair.zip", entries: [
            ("a.txt", Data("a".utf8)), ("b.txt", Data("b".utf8))
        ])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let cancellation = CancellationBox()
        let moveItem: ArchiveMoveOperation = { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            if source.path.contains(".range-commander-extract-") {
                cancellation.cancel?()
            }
        }
        let service = SystemArchiveService(moveItem: moveItem)
        let task = Task {
            try await service.extractArchive(archive, to: destination)
        }
        cancellation.cancel = { task.cancel() }

        do {
            _ = try await task.value
            XCTFail("Expected cancellation during commit")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("b.txt").path))
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    func testExtractionCancellationDuringStagingCleanupCommitsWithoutRollback() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "pair.zip", entries: [("a.txt", Data("a".utf8))])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let cancellation = CancellationBox()
        let removeItem: ArchiveRemoveOperation = { url in
            try FileManager.default.removeItem(at: url)
            if url.lastPathComponent.hasPrefix(".range-commander-extract-") {
                cancellation.cancel?()
            }
        }
        let service = SystemArchiveService(removeItem: removeItem)
        let task = Task {
            try await service.extractArchive(archive, to: destination)
        }
        cancellation.cancel = { task.cancel() }

        let result = try await task.value
        XCTAssertEqual(result, ArchiveResult(archive: archive, itemCount: 1))
        XCTAssertEqual(
            FileManager.default.contents(atPath: destination.appendingPathComponent("a.txt").path),
            Data("a".utf8)
        )
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    func testExtractionCancellationReportsRollbackFailureBeforeCancelled() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "pair.zip", entries: [
            ("a.txt", Data("a".utf8)), ("b.txt", Data("b".utf8))
        ])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let cancellation = CancellationBox()
        let moveItem: ArchiveMoveOperation = { source, target in
            if source.path.contains(".range-commander-extract-") {
                try FileManager.default.moveItem(at: source, to: target)
                cancellation.cancel?()
                return
            }
            if source.path == destination.appendingPathComponent("a.txt").path,
               target.path.contains(".range-commander-extract-") {
                throw ArchiveServiceError.processFailed("injected rollback failure")
            }
            try FileManager.default.moveItem(at: source, to: target)
        }
        let service = SystemArchiveService(moveItem: moveItem)
        let task = Task {
            try await service.extractArchive(archive, to: destination)
        }
        cancellation.cancel = { task.cancel() }

        do {
            _ = try await task.value
            XCTFail("Expected rollback failure")
        } catch let error as ArchiveServiceError {
            guard case .rollbackFailed(let path) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(path, destination.appendingPathComponent("a.txt"))
        }
    }

    func testCreateRechecksCollisionBeforePublishing() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let archive = root.appendingPathComponent("note.zip")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        let moveItem: ArchiveMoveOperation = { source, target in
            XCTAssertTrue(source.lastPathComponent.hasPrefix(".range-commander-archive-"))
            FileManager.default.createFile(atPath: target.path, contents: Data("keep".utf8))
            try FileManager.default.moveItem(at: source, to: target)
        }
        let service = SystemArchiveService(moveItem: moveItem)

        do {
            _ = try await service.createArchive([source], format: .zip, destination: archive)
            XCTFail("Expected the commit-time collision")
        } catch { }

        XCTAssertEqual(FileManager.default.contents(atPath: archive.path), Data("keep".utf8))
        XCTAssertTrue(try archiveArtifacts(in: root).isEmpty)
    }

    func testInvalidArchiveRemovesStagingAndNewDestination() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("broken.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: archive.path, contents: Data())

        let service = SystemArchiveService()

        do {
            _ = try await service.extractArchive(archive, to: destination)
            XCTFail("Expected invalid archive data to be rejected")
        } catch is ArchiveServiceError { }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testExtractionCancellationRemovesStagingAndPreservesExistingDestination() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("slow.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        let existing = destination.appendingPathComponent("existing.txt")
        _ = try await makeZIPArchive(in: root, named: "slow.zip", entries: [("partial.txt", Data("partial".utf8))])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: existing.path, contents: Data("keep".utf8))

        let service = SystemArchiveService()
        let cancellation = CancellationBox()
        let task = Task {
            try await service.extractArchive(archive, to: destination) { progress in
                if progress.completedItems == 0, progress.totalItems != nil { cancellation.cancel?() }
            }
        }
        cancellation.cancel = { task.cancel() }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        }

        XCTAssertEqual(FileManager.default.contents(atPath: existing.path), Data("keep".utf8))
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("partial.txt").path))
    }

    func testInvalidArchiveCleanupFailureIsVisible() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("broken.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: archive.path, contents: Data())

        let removeItem: ArchiveRemoveOperation = { _ in
            throw NSError(domain: "RangeCommanderTests", code: 1)
        }
        let service = SystemArchiveService(removeItem: removeItem)

        do {
            _ = try await service.extractArchive(archive, to: destination)
            XCTFail("Expected a visible cleanup failure")
        } catch let error as ArchiveServiceError {
            guard case .cleanupFailed(let path) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(path.lastPathComponent.hasPrefix(".range-commander-extract-"))
        }
    }

    func testExtractionCommitFailureRollsBackWithoutResidue() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "pair.zip", entries: [
            ("a.txt", Data("a".utf8)), ("b.txt", Data("b".utf8))
        ])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let moveItem: ArchiveMoveOperation = { source, target in
            if source.lastPathComponent == "b.txt",
               source.path.contains(".range-commander-extract-") {
                throw ArchiveServiceError.processFailed("injected commit failure")
            }
            try FileManager.default.moveItem(at: source, to: target)
        }
        let service = SystemArchiveService(moveItem: moveItem)

        do {
            _ = try await service.extractArchive(archive, to: destination)
            XCTFail("Expected the injected commit failure")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .processFailed("injected commit failure"))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("b.txt").path))
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    func testExtractionRollbackFailureIsVisible() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("pair.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await makeZIPArchive(in: root, named: "pair.zip", entries: [
            ("a.txt", Data("a".utf8)), ("b.txt", Data("b".utf8))
        ])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let moveItem: ArchiveMoveOperation = { source, target in
            if source.lastPathComponent == "b.txt",
               source.path.contains(".range-commander-extract-") {
                throw ArchiveServiceError.processFailed("injected commit failure")
            }
            if source.lastPathComponent == "a.txt",
               source.path.hasPrefix(destination.path + "/"),
               target.path.contains(".range-commander-extract-") {
                throw ArchiveServiceError.processFailed("injected rollback failure")
            }
            try FileManager.default.moveItem(at: source, to: target)
        }
        let service = SystemArchiveService(moveItem: moveItem)

        do {
            _ = try await service.extractArchive(archive, to: destination)
            XCTFail("Expected a visible rollback failure")
        } catch let error as ArchiveServiceError {
            guard case .rollbackFailed(let path) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(path, destination.appendingPathComponent("a.txt"))
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path))
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    func testCreateStopsWhenReadingAFolderFails() async throws {
        for format in [ArchiveFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let folder = root.appendingPathComponent("photos", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for name in ["a.txt", "b.txt", "c.txt"] {
                try Data(name.utf8).write(to: folder.appendingPathComponent(name))
            }
            let archive = root.appendingPathComponent("photos.\(format == .zip ? "zip" : "tar")")
            // After one real entry, the folder cannot be read any further.
            let log = DirectoryReadLog(failAfterRealEntries: 1)
            let service = SystemArchiveService(readDirectory: { log.read($0) })

            do {
                _ = try await service.createArchive([folder], format: format, destination: archive)
                XCTFail("\(format): an archive with missing items was reported as complete")
            } catch FileManagerError.readFailed(let url, let code) {
                XCTAssertEqual(url.standardizedFileURL.path, folder.standardizedFileURL.path, "\(format)")
                XCTAssertEqual(code, EIO, "\(format)")
            } catch {
                XCTFail("\(format): unexpected error \(error)")
            }

            XCTAssertTrue(log.failed, "\(format): the read error was not injected")
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path), "\(format)")
            XCTAssertTrue(try archiveArtifacts(in: root).isEmpty, "\(format)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["a.txt", "b.txt", "c.txt"])
        }
    }

    func testCreateClearsErrnoBeforeEveryFolderReadAndArchivesNestedFolders() async throws {
        let root = try temporaryDirectory()
        let album = root.appendingPathComponent("album", isDirectory: true)
        let files = ["a.txt", "sub/b.txt", "sub/deeper/c.txt"]
        for path in files {
            let file = album.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        try FileManager.default.createDirectory(at: album.appendingPathComponent("empty"), withIntermediateDirectories: false)
        let archive = root.appendingPathComponent("album.zip")
        // Every successful read leaves a stale error code behind, which must not end a folder as failed.
        let log = DirectoryReadLog(failAfterRealEntries: nil, leavesStaleErrno: true)
        let service = SystemArchiveService(readDirectory: { log.read($0) })

        _ = try await service.createArchive([album], format: .zip, destination: archive)

        XCTAssertFalse(log.entryErrnos.isEmpty)
        XCTAssertEqual(log.entryErrnos.filter { $0 != 0 }, [], "readdir was called with a stale errno")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: destination)
        for path in files {
            XCTAssertEqual(FileManager.default.contents(atPath: destination.appendingPathComponent("album/\(path)").path), Data(path.utf8), path)
        }
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("album/empty").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertTrue(try archiveArtifacts(in: root).isEmpty)
    }

    /// #230: a TAR.GZ whose gzip trailer CRC32 is wrong inflates without error, and the TAR reader
    /// stops at its end-of-archive blocks, so the trailer must be verified before anything is published.
    func testTarGzWithFlippedTrailerCRCIsNotExtractedAndLeavesNothing() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarGzWithDeterministicPayload(in: root, named: "intact.tar.gz")

        var bytes = try Data(contentsOf: intact)
        bytes[bytes.count - 8] ^= 0xFF // first byte of the gzip trailer CRC32
        let broken = root.appendingPathComponent("bad-crc.tar.gz")
        try bytes.write(to: broken)

        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            _ = try await SystemArchiveService().extractArchive(broken, to: destination)
            XCTFail("A TAR.GZ with a damaged gzip trailer must not extract")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
            XCTAssertTrue(error.localizedDescription.contains(L10n.string("archive.test.error.damaged")), error.localizedDescription)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    func testTarGzWithFlippedTrailerISIZEIsNotExtractedAndLeavesNothing() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarGzWithDeterministicPayload(in: root, named: "intact.tar.gz")

        var bytes = try Data(contentsOf: intact)
        bytes[bytes.count - 4] ^= 0xFF // first byte of the gzip trailer ISIZE
        let broken = root.appendingPathComponent("bad-isize.tar.gz")
        try bytes.write(to: broken)

        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            _ = try await SystemArchiveService().extractArchive(broken, to: destination)
            XCTFail("A TAR.GZ with a damaged gzip trailer ISIZE must not extract")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
            XCTAssertTrue(error.localizedDescription.contains(L10n.string("archive.test.error.damaged")), error.localizedDescription)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    @MainActor
    func testTarGzSelectionExtractionWithFlippedTrailerCRCFailsAndLeavesNoStageFolder() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarGzWithDeterministicPayload(in: root, named: "intact.tar.gz")

        var bytes = try Data(contentsOf: intact)
        bytes[bytes.count - 8] ^= 0xFF // first byte of the gzip trailer CRC32
        let broken = root.appendingPathComponent("bad-crc-selected.tar.gz")
        try bytes.write(to: broken)

        let identity = try ArchiveIndex.identity(of: broken)
        let stagesBefore = try selectedStagingArtifacts()
        do {
            _ = try SystemArchiveService().stageSelectedEntries(
                archive: broken,
                paths: ["payload.bin"],
                expectedIdentity: identity
            )
            XCTFail("Selection staging of a TAR.GZ with a damaged gzip trailer must fail")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])

        let destination = root.appendingPathComponent("selected-out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let plan = try ArchiveSelectionExtractionPlan(archive: broken, paths: ["payload.bin"], destination: destination)
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("Selection extraction plan of a TAR.GZ with a damaged gzip trailer must fail")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])
        XCTAssertFalse(history.canUndo)
    }

    func testIntactZeroPaddedAndMultiMemberTarGzExtractByteForByteIdentically() async throws {
        let root = try temporaryDirectory()
        let sourceDir = root.appendingPathComponent("bundle", isDirectory: true)
        let nestedDir = sourceDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let payload = deterministicPayload(count: 200 * 1024, seed: 0x230_BEEF)
        let note = Data("Intact, zero-padded, and multi-member TAR.GZ\n".utf8)
        try payload.write(to: sourceDir.appendingPathComponent("payload.bin"))
        try note.write(to: nestedDir.appendingPathComponent("note.txt"))

        let intact = root.appendingPathComponent("intact.tar.gz")
        _ = try await SystemArchiveService().createArchive([sourceDir], format: .tarGz, destination: intact)

        let zeroPadded = root.appendingPathComponent("zero-padded.tar.gz")
        var paddedBytes = try Data(contentsOf: intact)
        paddedBytes.append(Data(repeating: 0, count: 10_240))
        try paddedBytes.write(to: zeroPadded)

        let plainTar = root.appendingPathComponent("plain.tar")
        _ = try await SystemArchiveService().createArchive([sourceDir], format: .tar, destination: plainTar)
        let tarBytes = try Data(contentsOf: plainTar)
        let splitPoint = tarBytes.count / 2
        let part1 = root.appendingPathComponent("part1.bin")
        let part2 = root.appendingPathComponent("part2.bin")
        try tarBytes.prefix(splitPoint).write(to: part1)
        try tarBytes.dropFirst(splitPoint).write(to: part2)
        let gz1 = try gzipBytes(of: part1)
        let gz2 = try gzipBytes(of: part2)
        let multiMember = root.appendingPathComponent("multi-member.tar.gz")
        try (gz1 + gz2).write(to: multiMember)

        for (label, archive) in [("intact", intact), ("zero-padded", zeroPadded), ("multi-member", multiMember)] {
            let destination = root.appendingPathComponent("out-\(label)", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            _ = try await SystemArchiveService().extractArchive(archive, to: destination)
            XCTAssertEqual(
                try Data(contentsOf: destination.appendingPathComponent("bundle/payload.bin")),
                payload,
                label
            )
            XCTAssertEqual(
                try Data(contentsOf: destination.appendingPathComponent("bundle/nested/note.txt")),
                note,
                label
            )
            XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty, label)
        }
    }

    func testTarGzExtractionCancellationDuringGzipVerificationRollsBackCleanly() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarGzWithDeterministicPayload(in: root, named: "intact.tar.gz")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let hookCalled = HookFlag()
        let service = SystemArchiveService(beforeGzipVerification: {
            hookCalled.mark()
            withUnsafeCurrentTask { $0?.cancel() }
        })

        do {
            _ = try await service.extractArchive(intact, to: destination)
            XCTFail("Expected cancellation during gzip verification")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Expected ArchiveServiceError.cancelled, got \(error)")
        }
        XCTAssertTrue(hookCalled.value, "Gzip verification hook was never reached")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
    }

    @MainActor
    func testTarGzSelectionExtractionCancellationDuringGzipVerificationRollsBackCleanly() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarGzWithDeterministicPayload(in: root, named: "intact.tar.gz")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)

        let stagesBefore = try selectedStagingArtifacts()
        let plan = try ArchiveSelectionExtractionPlan(archive: intact, paths: ["payload.bin"], destination: destination)
        let history = OperationHistory()
        let hookCalled = HookFlag()
        do {
            try await plan.execute(
                using: SafeFileOperations(history: history),
                progress: { _ in },
                beforeGzipVerification: {
                    hookCalled.mark()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            )
            XCTFail("Expected cancellation during selection gzip verification")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Expected ArchiveServiceError.cancelled, got \(error)")
        }
        XCTAssertTrue(hookCalled.value, "Selection gzip verification hook was never reached")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])
        XCTAssertFalse(history.canUndo)
    }

    func testIntactPaddedTarXzAndBz2ExtractByteForByte() async throws {
        for ext in ["xz", "bz2"] {
            let root = try temporaryDirectory()
            let archive = ext == "xz"
                ? try await makeTarXzWithDeterministicPayload(in: root, named: "intact.tar.xz")
                : try await makeTarBz2WithDeterministicPayload(in: root, named: "intact.tar.bz2")
            let destination = root.appendingPathComponent("out")
            _ = try await SystemArchiveService().extractArchive(archive, to: destination)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload.bin")),
                           try Data(contentsOf: root.appendingPathComponent("payload.bin")), ext)
        }
    }

    func testCreatedTarXzExtractsNestedFileByteForByte() async throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let expected = deterministicPayload(count: 64 * 1024, seed: 233)
        try expected.write(to: folder.appendingPathComponent("nested/file.bin"))
        let archive = root.appendingPathComponent("created.tar.xz")
        let destination = root.appendingPathComponent("out")
        let service = SystemArchiveService()
        _ = try await service.createArchive([folder], format: .tarXz, destination: archive)
        _ = try await service.extractArchive(archive, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/nested/file.bin")), expected)
    }

    @MainActor
    func testTarXzVerificationCancellationRollsBackWholeExtraction() async throws {
        try await assertTarXzVerificationCancellation(selected: false)
    }

    @MainActor
    func testTarXzVerificationCancellationRollsBackSelectedExtraction() async throws {
        try await assertTarXzVerificationCancellation(selected: true)
    }

    @MainActor
    private func assertTarXzVerificationCancellation(selected: Bool) async throws {
        let root = try temporaryDirectory()
        let archive = try await makeTarXzWithDeterministicPayload(in: root, named: "intact.tar.xz")
        let destination = root.appendingPathComponent(selected ? "selected" : "whole")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let stagesBefore = try selectedStagingArtifacts()
        let hookCalled = HookFlag()
        let cancel: @Sendable () -> Void = {
            hookCalled.mark()
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let history = OperationHistory()
        do {
            if selected {
                let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["payload.bin"], destination: destination)
                try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in },
                                       beforeGzipVerification: cancel)
            } else {
                _ = try await SystemArchiveService(beforeGzipVerification: cancel).extractArchive(archive, to: destination)
            }
            XCTFail("Expected cancellation during xz verification")
        } catch let error as ArchiveServiceError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertTrue(hookCalled.value)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty)
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])
        XCTAssertFalse(history.canUndo)
    }

    private func damagedTarXz(in root: URL) async throws -> URL {
        let intact = try await makeTarXzWithDeterministicPayload(in: root, named: "intact.tar.xz")
        var bytes = try Data(contentsOf: intact)
        XCTAssertEqual(Array(bytes.suffix(2)), Array("YZ".utf8), "Expected the xz stream footer magic at the end")
        bytes[bytes.count - 12] ^= 0xFF // first byte of the xz stream footer CRC32
        let broken = root.appendingPathComponent("bad-footer.tar.xz")
        try bytes.write(to: broken)
        return broken
    }

    @MainActor
    func testTarXzDamagedFooterPreventsSelectionStagingAndUndo() async throws {
        let root = try temporaryDirectory()
        let archive = try await damagedTarXz(in: root)
        let stagesBefore = try selectedStagingArtifacts()
        let paths = ["payload.bin"]
        do {
            let stage = try SystemArchiveService().stageSelectedEntries(
                archive: archive, paths: paths, expectedIdentity: ArchiveIndex.identity(of: archive)
            )
            try FileManager.default.removeItem(at: stage.url)
            XCTFail("Staging accepted a damaged footer")
        } catch ArchiveTestError.damagedArchive { }
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])

        let destination = root.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: paths, destination: destination)
        let history = OperationHistory()
        do {
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
            XCTFail("Selection accepted a damaged footer")
        } catch ArchiveTestError.damagedArchive { }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [])
        XCTAssertFalse(history.canUndo)
    }

    /// #233: the TAR reader stops at its end-of-archive blocks, so damage at the end of an xz stream
    /// (stream footer CRC32) is only found by reading the whole compressed stream.
    func testTarXzWithDamagedStreamFooterIsNotExtractedAndLeavesNothing() async throws {
        let root = try temporaryDirectory()
        let broken = try await damagedTarXz(in: root)
        try await assertDamagedArchiveExtractsNothing(broken, in: root)
    }

    /// #233: bzip2's combined stream CRC sits after the last block, past the TAR end-of-archive blocks.
    func testTarBz2WithDamagedStreamCRCIsNotExtractedAndLeavesNothing() async throws {
        let root = try temporaryDirectory()
        let intact = try await makeTarBz2WithDeterministicPayload(in: root, named: "intact.tar.bz2")
        var bytes = try Data(contentsOf: intact)
        bytes[bytes.count - 2] ^= 0xFF // inside the 32-bit combined stream CRC, whatever the bit padding
        let broken = root.appendingPathComponent("bad-crc.tar.bz2")
        try bytes.write(to: broken)
        try await assertDamagedArchiveExtractsNothing(broken, in: root)
    }

    private func assertDamagedArchiveExtractsNothing(_ broken: URL, in root: URL,
                                                     file: StaticString = #filePath, line: UInt = #line) async throws {
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            _ = try await SystemArchiveService().extractArchive(broken, to: destination)
            XCTFail("An archive with a damaged end of its compressed stream must not extract", file: file, line: line)
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)", file: file, line: line)
            }
            XCTAssertFalse(detail.isEmpty, file: file, line: line)
            XCTAssertTrue(error.localizedDescription.contains(L10n.string("archive.test.error.damaged")),
                          error.localizedDescription, file: file, line: line)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], file: file, line: line)
        XCTAssertTrue(try extractionArtifacts(in: destination).isEmpty, file: file, line: line)
    }

    /// A TAR followed by 256 KiB of zero padding (valid, ignored by TAR readers), so the end of the
    /// compressed stream lies well past the decoder output that holds the TAR end-of-archive blocks.
    private func makePaddedTarWithDeterministicPayload(in root: URL, seed: UInt64) async throws -> Data {
        let source = root.appendingPathComponent("payload.bin")
        try deterministicPayload(count: 200 * 1024, seed: seed).write(to: source)
        let tar = root.appendingPathComponent("payload.tar")
        _ = try await SystemArchiveService().createArchive([source], format: .tar, destination: tar)
        var bytes = try Data(contentsOf: tar)
        try FileManager.default.removeItem(at: tar)
        bytes.append(Data(repeating: 0, count: 256 * 1024))
        return bytes
    }

    private func makeTarXzWithDeterministicPayload(in root: URL, named name: String) async throws -> URL {
        let tar = try await makePaddedTarWithDeterministicPayload(in: root, seed: 0x233_C0DE)
        // The Compression framework's LZMA output is a complete xz stream.
        let compressed = try (tar as NSData).compressed(using: .lzma) as Data
        let archive = root.appendingPathComponent(name)
        try compressed.write(to: archive)
        return archive
    }

    private func makeTarBz2WithDeterministicPayload(in root: URL, named name: String) async throws -> URL {
        let tarBytes = try await makePaddedTarWithDeterministicPayload(in: root, seed: 0x233_B2B2)
        let tar = root.appendingPathComponent("padded.tar")
        try tarBytes.write(to: tar)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bzip2")
        process.arguments = ["-c", tar.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try FileManager.default.removeItem(at: tar)
        let archive = root.appendingPathComponent(name)
        try data.write(to: archive)
        return archive
    }

    private func deterministicPayload(count: Int, seed: UInt64) -> Data {
        var generator = seed
        return Data((0..<count).map { _ -> UInt8 in
            generator = generator &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: generator >> 33)
        })
    }

    private func makeTarGzWithDeterministicPayload(in root: URL, named name: String) async throws -> URL {
        let source = root.appendingPathComponent("payload.bin")
        try deterministicPayload(count: 200 * 1024, seed: 0x230_C0DE).write(to: source)
        let archive = root.appendingPathComponent(name)
        _ = try await SystemArchiveService().createArchive([source], format: .tarGz, destination: archive)
        return archive
    }

    private func gzipBytes(of file: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-n", "-c", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return data
    }

    // MARK: - #273: concatenated compressed streams and rarely used filters

    private enum StreamCodec: String, CaseIterable {
        case gzip, xz, bzip2
        var fileExtension: String { switch self { case .gzip: "tar.gz"; case .xz: "tar.xz"; case .bzip2: "tar.bz2" } }
        /// Offset from the end of one stream of a byte that only its integrity check covers: the gzip
        /// CRC32, the xz stream footer CRC32, and bzip2's combined stream CRC.
        var checkOffsetFromEnd: Int { switch self { case .gzip: 8; case .xz: 12; case .bzip2: 2 } }
    }

    /// A TAR with a 200 KiB payload, cut into two halves of the TAR and 256 KiB of the zero padding
    /// that TAR readers ignore. Compressed as one stream per part, the last stream ends past the TAR
    /// end-of-archive blocks, where only the verification of the whole stream reads.
    private func concatenationParts(in root: URL) async throws -> (parts: [Data], payload: Data) {
        let payload = deterministicPayload(count: 200 * 1024, seed: 0x273_CA75)
        let source = root.appendingPathComponent("payload.bin")
        try payload.write(to: source)
        let tar = root.appendingPathComponent("payload.tar")
        _ = try await SystemArchiveService().createArchive([source], format: .tar, destination: tar)
        let bytes = try Data(contentsOf: tar)
        try FileManager.default.removeItem(at: tar)
        let half = bytes.count / 2
        return ([Data(bytes.prefix(half)), Data(bytes.dropFirst(half)), Data(repeating: 0, count: 256 * 1024)], payload)
    }

    private func compressedStream(_ data: Data, _ codec: StreamCodec, in root: URL) throws -> Data {
        switch codec {
        // The Compression framework's LZMA output is a complete xz stream.
        case .xz: return try (data as NSData).compressed(using: .lzma) as Data
        case .gzip: return try systemTool("/usr/bin/gzip", ["-n", "-c"], input: data, in: root)
        case .bzip2: return try systemTool("/usr/bin/bzip2", ["-c"], input: data, in: root)
        }
    }

    /// Runs a tool that macOS ships at a fixed path on a copy of `input` and returns its output.
    private func systemTool(_ path: String, _ arguments: [String], input: Data? = nil, in root: URL) throws -> Data {
        guard FileManager.default.isExecutableFile(atPath: path) else { throw XCTSkip("\(path) is not available") }
        let inputFile = root.appendingPathComponent("tool-input-\(UUID().uuidString)")
        if let input { try input.write(to: inputFile) }
        defer { try? FileManager.default.removeItem(at: inputFile) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments + (input == nil ? [] : [inputFile.path])
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, ([path] + arguments).joined(separator: " "))
        return output
    }

    /// Whole and selected extraction must both give the payload, and the selection's Undo removes it.
    @MainActor
    private func assertExtractsPayload(_ archive: URL, _ payload: Data, in root: URL, _ label: String,
                                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let whole = root.appendingPathComponent("whole-\(UUID().uuidString)")
        _ = try await SystemArchiveService().extractArchive(archive, to: whole)
        XCTAssertEqual(try Data(contentsOf: whole.appendingPathComponent("payload.bin")), payload, label, file: file, line: line)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: whole.path), ["payload.bin"], label, file: file, line: line)

        let selected = root.appendingPathComponent("selected-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let history = OperationHistory()
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["payload.bin"], destination: selected)
        try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: selected.appendingPathComponent("payload.bin")), payload, label, file: file, line: line)
        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.path), [], label, file: file, line: line)
    }

    /// Whole and selected extraction must both refuse the archive and leave an empty destination,
    /// no staging folder and no Undo. Returns both errors.
    @MainActor
    private func refusedWithoutTrace(_ archive: URL, in root: URL, _ label: String,
                                     whole wholeService: SystemArchiveService = SystemArchiveService(),
                                     beforeVerification: (@Sendable () -> Void)? = nil,
                                     file: StaticString = #filePath, line: UInt = #line) async throws -> [Error] {
        let stagesBefore = try selectedStagingArtifacts()
        var errors: [Error] = []
        let whole = root.appendingPathComponent("whole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: false)
        do {
            // Its own task: a cancelling hook cancels the task that runs the extraction.
            try await Task { _ = try await wholeService.extractArchive(archive, to: whole) }.value
            XCTFail("\(label): whole extraction succeeded", file: file, line: line)
        } catch { errors.append(error) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: whole.path), [], label, file: file, line: line)

        let selected = root.appendingPathComponent("selected-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let history = OperationHistory()
        do {
            let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["payload.bin"], destination: selected)
            try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in },
                                   beforeGzipVerification: beforeVerification)
            XCTFail("\(label): selected extraction succeeded", file: file, line: line)
        } catch { errors.append(error) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.path), [], label, file: file, line: line)
        XCTAssertEqual(try selectedStagingArtifacts().subtracting(stagesBefore), [], label, file: file, line: line)
        XCTAssertFalse(history.canUndo, label, file: file, line: line)
        return errors
    }

    private func assertDamaged(_ errors: [Error], _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(errors.count, 2, label, file: file, line: line)
        for error in errors {
            guard case ArchiveTestError.damagedArchive(let detail) = error else {
                return XCTFail("\(label): expected damagedArchive, got \(error)", file: file, line: line)
            }
            XCTAssertFalse(detail.isEmpty, label, file: file, line: line)
        }
    }

    /// #273: several gzip members, xz streams or bzip2 streams one after another are one valid
    /// stream, also with the padding the format allows between them (xz Stream Padding).
    @MainActor
    func testConcatenatedGzipXzAndBzip2StreamsExtractByteForByte() async throws {
        for codec in StreamCodec.allCases {
            let root = try temporaryDirectory()
            let (parts, payload) = try await concatenationParts(in: root)
            let streams = try parts.map { try compressedStream($0, codec, in: root) }
            let concatenated = root.appendingPathComponent("concatenated." + codec.fileExtension)
            try streams.reduce(Data(), +).write(to: concatenated)
            try await assertExtractsPayload(concatenated, payload, in: root, "\(codec) concatenated")
            if codec == .xz {
                // Stream Padding: a multiple of four zero bytes between and after streams.
                let padded = root.appendingPathComponent("padded." + codec.fileExtension)
                let padding = Data(repeating: 0, count: 8)
                try (streams[0] + padding + streams[1] + Data(repeating: 0, count: 4) + streams[2] + padding).write(to: padded)
                try await assertExtractsPayload(padded, payload, in: root, "xz with stream padding")
            }
        }
    }

    /// #273: zero bytes that the format does not allow between streams (any in gzip and bzip2, xz
    /// padding that is not a multiple of four bytes). Inside the TAR data every codec refuses them
    /// without a trace. After the stream that holds the TAR end, gzip and xz still refuse them, but
    /// libarchive's bzip2 decoder ends at the first byte that does not start a stream and
    /// ignores the rest, like `bzip2 -t` ("trailing garbage after EOF ignored"). The TAR data before
    /// it is complete and checked, so that extraction succeeds with the correct content.
    /// Zeros after the last gzip member stay accepted padding
    /// (`testIntactZeroPaddedAndMultiMemberTarGzExtractByteForByteIdentically`).
    @MainActor
    func testZeroBytesBetweenConcatenatedStreams() async throws {
        for codec in StreamCodec.allCases {
            let root = try temporaryDirectory()
            let (parts, payload) = try await concatenationParts(in: root)
            let streams = try parts.map { try compressedStream($0, codec, in: root) }
            let zeros = Data(repeating: 0, count: codec == .xz ? 3 : 512)
            // Between the TAR's own streams, and between its end and the padding stream.
            for gap in [1, 2] {
                var bytes = Data()
                for (index, stream) in streams.enumerated() { bytes += (index == gap ? zeros : Data()) + stream }
                let archive = root.appendingPathComponent("gap-\(gap)." + codec.fileExtension)
                try bytes.write(to: archive)
                let label = "\(codec) zeros before stream \(gap + 1)"
                if codec == .bzip2 && gap == 2 {
                    try await assertExtractsPayload(archive, payload, in: root, label)
                    continue
                }
                let errors = try await refusedWithoutTrace(archive, in: root, label)
                // Only gzip has read the whole TAR when it meets them; xz already fails the TAR read.
                if codec == .gzip && gap == 2 { assertDamaged(errors, label) } else { XCTAssertEqual(errors.count, 2, label) }
            }
        }
    }

    /// #273: damage at the end of any stream of a concatenation leaves nothing behind. The end of
    /// the last stream lies past the TAR end-of-archive blocks; the first one inside the TAR data.
    @MainActor
    func testDamagedEndOfAnyConcatenatedStreamLeavesNothingBehind() async throws {
        for codec in StreamCodec.allCases {
            let root = try temporaryDirectory()
            let (parts, _) = try await concatenationParts(in: root)
            let streams = try parts.map { try compressedStream($0, codec, in: root) }
            if codec == .xz { XCTAssertTrue(streams.allSatisfy { $0.suffix(2) == Data("YZ".utf8) }) }
            for damaged in [0, streams.count - 1] {
                var copy = streams
                copy[damaged][copy[damaged].count - codec.checkOffsetFromEnd] ^= 0xFF
                let archive = root.appendingPathComponent("damaged-\(damaged)." + codec.fileExtension)
                try copy.reduce(Data(), +).write(to: archive)
                let label = "\(codec) damaged stream \(damaged + 1) of \(streams.count)"
                let errors = try await refusedWithoutTrace(archive, in: root, label)
                if damaged == streams.count - 1 { assertDamaged(errors, label) } else { XCTAssertEqual(errors.count, 2, label) }
            }
        }
    }

    /// #273: cancelling while the concatenation is verified to its end leaves nothing behind.
    @MainActor
    func testCancellationWhileVerifyingConcatenatedStreamsLeavesNothingBehind() async throws {
        for codec in StreamCodec.allCases {
            let root = try temporaryDirectory()
            let (parts, _) = try await concatenationParts(in: root)
            let archive = root.appendingPathComponent("concatenated." + codec.fileExtension)
            try parts.map { try compressedStream($0, codec, in: root) }.reduce(Data(), +).write(to: archive)
            let reached = HookFlag()
            let cancel: @Sendable () -> Void = {
                reached.mark()
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let errors = try await refusedWithoutTrace(archive, in: root, "\(codec) cancelled",
                                                       whole: SystemArchiveService(beforeGzipVerification: cancel),
                                                       beforeVerification: cancel)
            XCTAssertTrue(reached.value, "\(codec): the verification was never reached")
            for error in errors { XCTAssertEqual(error as? ArchiveServiceError, .cancelled, "\(codec): \(error)") }
        }
    }

    /// #273: libarchive also detects lzip, lzma, compress (.Z), uuencode and RPM. The app registers
    /// their decoders in-process (`register_in_process_read_filters`), so it browses and extracts
    /// them like the main formats. An RPM is named by the filter of its payload (here gzip).
    @MainActor
    func testRarelyUsedFiltersBrowseAndExtractCorrectly() async throws {
        let root = try temporaryDirectory()
        let payload = deterministicPayload(count: 200 * 1024, seed: 0x273_F17E)
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try payload.write(to: source.appendingPathComponent("payload.bin"))
        var archives: [(URL, String)] = []
        for (name, option, filter) in [("sample.tar.lz", "--lzip", "lzip"), ("sample.tar.lzma", "--lzma", "lzma"),
                                       ("sample.tar.Z", "-Z", "compress"), ("sample.tar.uu", "--uuencode", "uu")] {
            let archive = root.appendingPathComponent(name)
            _ = try systemTool("/usr/bin/tar", ["-c", option, "-f", archive.path, "-C", source.path, "payload.bin"], in: root)
            archives.append((archive, filter))
        }
        archives.append((try makeRPM(containing: source.appendingPathComponent("payload.bin"), in: root), "gzip"))
        for (archive, filter) in archives {
            let index = try ArchiveIndex.open(archive)
            XCTAssertTrue(index.detectedFilter.lowercased().contains(filter), "\(archive.lastPathComponent): \(index.detectedFilter)")
            XCTAssertEqual(try index.items(in: "").map(\.name), ["payload.bin"], archive.lastPathComponent)
            try await assertExtractsPayload(archive, payload, in: root, archive.lastPathComponent)
        }

        // lzip is the only one of them with an integrity check at its end (CRC32 and sizes). Its
        // decoder checks it as it decodes the TAR end, so the TAR read already fails.
        var damaged = try Data(contentsOf: archives[0].0)
        damaged[damaged.count - 20] ^= 0xFF
        let broken = root.appendingPathComponent("damaged.tar.lz")
        try damaged.write(to: broken)
        let errors = try await refusedWithoutTrace(broken, in: root, "damaged lzip trailer")
        XCTAssertEqual(errors.count, 2)
        for error in errors {
            guard case ArchiveServiceError.unreadableEntry = error else { return XCTFail("damaged lzip trailer: \(error)") }
        }
    }

    /// An RPM package: a 96-byte lead, an empty signature header and an empty main header, followed
    /// by a TAR.GZ payload (libarchive's RPM filter passes on whatever follows the headers).
    private func makeRPM(containing file: URL, in root: URL) throws -> URL {
        let payload = root.appendingPathComponent("rpm-payload.tar.gz")
        _ = try systemTool("/usr/bin/tar", ["-c", "-z", "-f", payload.path, "-C", file.deletingLastPathComponent().path,
                                            file.lastPathComponent], in: root)
        var lead = Data([0xED, 0xAB, 0xEE, 0xDB, 3, 0, 0, 0, 0, 1])
        lead += Data("payload".utf8) + Data(repeating: 0, count: 66 - 7)
        lead += Data([0, 1, 0, 5]) + Data(repeating: 0, count: 16)
        XCTAssertEqual(lead.count, 96)
        let emptyHeader = Data([0x8E, 0xAD, 0xE8, 0x01]) + Data(repeating: 0, count: 12)
        let archive = root.appendingPathComponent("sample.rpm")
        try (lead + emptyHeader + emptyHeader + Data(contentsOf: payload)).write(to: archive)
        try FileManager.default.removeItem(at: payload)
        return archive
    }

    private func selectedStagingArtifacts() throws -> Set<String> {
        let temp = FileManager.default.temporaryDirectory
        guard FileManager.default.fileExists(atPath: temp.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: temp.path).filter {
            $0.hasPrefix("range-commander-selected-")
        })
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommanderArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeZIPArchive(
        in root: URL,
        named name: String = "fixture.zip",
        entries: [(path: String, contents: Data)]
    ) async throws -> URL {
        let sourceRoot = root.appendingPathComponent("inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: false)
        let sources = try entries.map { entry -> URL in
            let source = sourceRoot.appendingPathComponent(entry.path)
            try FileManager.default.createDirectory(
                at: source.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try entry.contents.write(to: source)
            return source
        }
        let archive = root.appendingPathComponent(name)
        _ = try await SystemArchiveService().createArchive(sources, format: .zip, destination: archive)
        return archive
    }

    private func archiveArtifacts(in root: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [],
            options: []
        ).filter { $0.lastPathComponent.hasPrefix(".range-commander-archive-") }
    }

    private func extractionArtifacts(in destination: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: destination.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: destination,
            includingPropertiesForKeys: [],
            options: []
        ).filter { $0.lastPathComponent.hasPrefix(".range-commander-extract-") }
    }
}

private final class CancellationBox: @unchecked Sendable {
    var cancel: (() -> Void)?
}

private final class HookFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var called = false
    func mark() { lock.withLock { called = true } }
    var value: Bool { lock.withLock { called } }
}

private final class ArchiveProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedValues: [ArchiveProgress] = []

    var values: [ArchiveProgress] {
        lock.lock()
        defer { lock.unlock() }
        return recordedValues
    }

    func append(_ progress: ArchiveProgress) {
        lock.lock()
        recordedValues.append(progress)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        recordedValues.removeAll()
        lock.unlock()
    }
}

/// Wraps `readdir` for archive creation: records `errno` at each call and can inject a read error.
private final class DirectoryReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private let failAfterRealEntries: Int?
    private let leavesStaleErrno: Bool
    private var realEntries = 0
    private var errnos: [Int32] = []
    private var didFail = false

    init(failAfterRealEntries: Int?, leavesStaleErrno: Bool = false) {
        self.failAfterRealEntries = failAfterRealEntries
        self.leavesStaleErrno = leavesStaleErrno
    }

    var entryErrnos: [Int32] { lock.withLock { errnos } }
    var failed: Bool { lock.withLock { didFail } }

    func read(_ directory: UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? {
        let code = errno
        let shouldFail = lock.withLock { () -> Bool in
            errnos.append(code)
            guard let limit = failAfterRealEntries, realEntries >= limit else { return false }
            didFail = true
            return true
        }
        if shouldFail {
            errno = EIO
            return nil
        }
        errno = 0
        guard let entry = readdir(directory) else { return nil }
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
        }
        if name != ".", name != ".." { lock.withLock { realEntries += 1 } }
        if leavesStaleErrno { errno = EIO }
        return entry
    }
}
