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
final class FolderSynchronizationTests: XCTestCase {
    private func fixture() throws -> (URL, URL, FolderComparisonSnapshot) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("folder-sync-\(UUID().uuidString)")
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right.appendingPathComponent("nested"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (left, right, .init(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right))
    }
    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
    private func mirrorJournalStore(for snapshot: FolderComparisonSnapshot) throws -> FolderMirrorJournalStore {
        try FolderMirrorJournalStore(directory: snapshot.leftRoot.deletingLastPathComponent()
            .appendingPathComponent("MirrorJournalStore", isDirectory: true))
    }
    private func storedMirrorJournals(for snapshot: FolderComparisonSnapshot) throws -> [FolderMirrorJournal] {
        let directory = snapshot.leftRoot.deletingLastPathComponent().appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let decoder = JSONDecoder()
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map { try decoder.decode(FolderMirrorJournal.self, from: Data(contentsOf: $0)) }
    }
    /// Quarantine folders live in the destination's parent, never inside the destination.
    private func mirrorQuarantines(beside destination: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".range-commander-mirror-") }
    }
    private func isolatedDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        return defaults
    }
    private func waitForPanelLoad(_ panel: PanelModel) async throws {
        try await waitUntil("synchronization panel load at \(panel.directory.path)") { !panel.isLoading }
    }
    private func plan(_ snapshot: FolderComparisonSnapshot, _ selections: [String: FolderCopyDirection]) async throws -> FolderCopyPlan {
        try FolderCopyService().makePlan(from: await FolderComparisonService().compare(snapshot), selections: selections)
    }
    private func mirrorPlan(_ snapshot: FolderComparisonSnapshot, direction: FolderCopyDirection = .leftToRight,
                            journals: FolderMirrorJournalStore? = nil) async throws -> FolderCopyPlan {
        let result = try await FolderComparisonService().compare(mirrorManifest(snapshot))
        return try FolderCopyService().makeMirrorPlan(from: result, direction: direction, journals: journals)
    }
    private func mirrorManifest(_ snapshot: FolderComparisonSnapshot) -> FolderComparisonSnapshot {
        FolderComparisonSnapshot(leftTabID: snapshot.leftTabID, leftRoot: snapshot.leftRoot,
            rightTabID: snapshot.rightTabID, rightRoot: snapshot.rightRoot,
            includeHiddenEntries: true, compareFileContents: true)
    }
    /// The cause and path of a mirror refusal; the message must name the path.
    private func refusal(_ error: Error) -> (FolderMirrorRefusal, String)? {
        guard let error = error as? FolderCopyError, case .mirrorUnsupported(let reason, let url) = error else {
            XCTFail("Expected a refusal that names its cause, got: \(error)")
            return nil
        }
        XCTAssertTrue(error.localizedMessage.contains(url.path), error.localizedMessage)
        // The plan names canonical paths (/private/var); the fixtures use /var. The item itself may be a link.
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return (reason, parent.appendingPathComponent(url.lastPathComponent).path)
    }
    /// Plans a mirror and returns its refusal, or nil when the plan was made.
    private func mirrorRefusal(_ snapshot: FolderComparisonSnapshot, direction: FolderCopyDirection = .leftToRight,
                               journals: FolderMirrorJournalStore? = nil) async throws -> (FolderMirrorRefusal, String)? {
        do {
            _ = try await mirrorPlan(snapshot, direction: direction, journals: journals)
            XCTFail("Expected the mirror plan to be refused")
            return nil
        } catch let error as FolderCopyError {
            return refusal(error)
        }
    }

    func testMirrorRecoveryRetiresOnlyWhenBothRootsMissing() throws {
        let (_, destination, snapshot) = try fixture()
        let store = try mirrorJournalStore(for: snapshot)
        let staging = destination.deletingLastPathComponent().appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var info = stat()
        XCTAssertEqual(lstat(destination.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        let journal = FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: snapshot.leftRoot,
            destinationRoot: destination, stagingRoot: staging, stagingIdentity: identity,
            destinationIdentity: identity, phase: .active, operations: [])
        try store.create(journal)
        XCTAssertEqual(try store.recoverable().count, 1)
        try FileManager.default.removeItem(at: staging)
        XCTAssertEqual(try store.recoverable().count, 1)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: destination)
        XCTAssertEqual(try store.recoverable().count, 1)
        try FileManager.default.removeItem(at: staging)
        XCTAssertTrue(try store.recoverable().isEmpty)
        XCTAssertEqual(try store.load(journal.id).phase, .abandoned)
        XCTAssertTrue(try store.recoverable().isEmpty)
    }

    private func activeMirrorJournal(_ destination: URL, staging: URL) throws -> FolderMirrorJournal {
        var info = stat()
        XCTAssertEqual(lstat(destination.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        return FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: destination, destinationRoot: destination,
            stagingRoot: staging, stagingIdentity: identity, destinationIdentity: identity, phase: .active, operations: [])
    }

    func testMirrorRecoveryKeepsRecordWhileVolumeIsDetached() throws {
        let (_, destination, snapshot) = try fixture()
        let store = try mirrorJournalStore(for: snapshot)
        let payload = destination.appendingPathComponent("payload")
        try write("keep", payload)
        let journal = try activeMirrorJournal(destination, staging: destination.appendingPathComponent(".stage"))
        try store.create(journal)
        let device = journal.destinationIdentity.device
        let mountPoint = destination.deletingLastPathComponent().path
        // Detached: the roots are absent and the mount point belongs to another device.
        let detached: (String) -> FolderMirrorJournalStore.PathProbe = { path in
            path.hasPrefix(mountPoint + "/") ? .missing : .exists(device: device &+ 1)
        }
        XCTAssertEqual(try store.recoverable(probe: detached).map(\.id), [journal.id])
        XCTAssertEqual(try store.load(journal.id).phase, .active)
        // An unreadable ancestor is uncertainty, not absence.
        let unreadable: (String) -> FolderMirrorJournalStore.PathProbe = { path in
            path.hasPrefix(mountPoint + "/") ? .missing : .uncertain
        }
        XCTAssertEqual(try store.recoverable(probe: unreadable).map(\.id), [journal.id])
        // Attached again: the same record is still offered and nothing was touched.
        XCTAssertEqual(try store.recoverable().map(\.id), [journal.id])
        XCTAssertEqual(try store.load(journal.id).phase, .active)
        XCTAssertEqual(try read(payload), "keep")
    }

    func testMirrorRecoveryScanKeepsRecordWhenProbeStalls() async throws {
        let (_, destination, snapshot) = try fixture()
        let directory = snapshot.leftRoot.deletingLastPathComponent().appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let journal = try activeMirrorJournal(destination, staging: destination)
        try FolderMirrorJournalStore(directory: directory).create(journal)
        let gate = DispatchSemaphore(value: 0)
        let work = BoundedFileSystemWork(limit: 1)
        let started = ProcessInfo.processInfo.systemUptime
        let offered = try await FolderMirrorJournalStore.scanRecoverable(directory: directory, work: work, timeout: 0.2) { _ in
            gate.wait()
            return .missing
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
        XCTAssertEqual(offered.map(\.id), [journal.id])
        // The stalled probe still holds the only slot; a repeated scan must not queue behind it.
        let repeated = try await FolderMirrorJournalStore.scanRecoverable(directory: directory, work: work, timeout: 0.2)
        XCTAssertEqual(repeated.map(\.id), [journal.id])
        XCTAssertEqual(try FolderMirrorJournalStore(directory: directory).load(journal.id).phase, .active)
        gate.signal()
    }

    func testMirrorRecoveryDiscardPreservesFiles() throws {
        let (_, destination, snapshot) = try fixture()
        let store = try mirrorJournalStore(for: snapshot)
        let payload = destination.appendingPathComponent("payload")
        try write("keep", payload)
        var info = stat()
        XCTAssertEqual(lstat(destination.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        let journal = FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: snapshot.leftRoot,
            destinationRoot: destination, stagingRoot: destination, stagingIdentity: identity,
            destinationIdentity: identity, phase: .active, operations: [])
        try store.create(journal)
        try store.abandon(journal)
        XCTAssertEqual(try read(payload), "keep")
        XCTAssertEqual(try store.load(journal.id).phase, .abandoned)
        XCTAssertTrue(try store.recoverable().isEmpty)
    }

    func testFolderMirrorPreviewRecomparesHiddenEntriesAndFileContents() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("folder-sync-mirror-preview-\(UUID().uuidString)")
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = left.appendingPathComponent("same.txt")
        let target = right.appendingPathComponent("same.txt")
        try write("new", source)
        try write("old", target)
        let sharedDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: sharedDate], ofItemAtPath: source.path)
        try FileManager.default.setAttributes([.modificationDate: sharedDate], ofItemAtPath: target.path)
        try write("hidden", left.appendingPathComponent(".hidden.txt"))

        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults())
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanelLoad(model.leftPanel)
        try await waitForPanelLoad(model.rightPanel)
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning { try await Task.sleep(nanoseconds: 5_000_000) }
        guard case .completed = model.folderComparisonPresentation?.status else { return XCTFail("Expected comparison") }
        model.beginFolderMirror()
        model.chooseFolderCopyDirection(.leftToRight)
        for _ in 0..<200 {
            if case .preview = model.folderComparisonPresentation?.copyFlow { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .preview(let preview)? = model.folderComparisonPresentation?.copyFlow else {
            return XCTFail("Expected Mirror preview")
        }
        XCTAssertTrue(preview.comparisonSnapshot.includeHiddenEntries)
        XCTAssertTrue(preview.comparisonSnapshot.compareFileContents)
        XCTAssertEqual(Set(preview.files.map(\.relativePath)), [".hidden.txt", "same.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent(".hidden.txt").path))
        XCTAssertEqual(try read(target), "old", "Preview must not write")
        model.cancelFolderCopyFlow()
    }

    /// The comparison list hides hidden items by default, but the Update preview lists every item it touches.
    func testFolderUpdatePreviewListsHiddenFileThatTheDefaultComparisonOmits() async throws {
        let (left, right, _) = try fixture()
        try write("hidden", left.appendingPathComponent(".hidden.txt"))
        try write("visible", left.appendingPathComponent("visible.txt"))

        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults())
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanelLoad(model.leftPanel)
        try await waitForPanelLoad(model.rightPanel)
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning { try await Task.sleep(nanoseconds: 5_000_000) }
        guard case .completed(let result)? = model.folderComparisonPresentation?.status else {
            return XCTFail("Expected comparison")
        }
        XCTAssertFalse(result.snapshot.includeHiddenEntries)
        XCTAssertEqual(result.differences.map(\.relativePath), ["visible.txt"])

        model.beginFolderUpdate()
        model.chooseFolderCopyDirection(.leftToRight)
        try await waitUntil("Update preview") {
            if case .preview? = model.folderComparisonPresentation?.copyFlow { return true }
            return false
        }
        guard case .preview(let preview)? = model.folderComparisonPresentation?.copyFlow else {
            return XCTFail("Expected Update preview")
        }
        XCTAssertTrue(preview.isUpdate)
        XCTAssertTrue(preview.comparisonSnapshot.includeHiddenEntries)
        XCTAssertEqual(Set(preview.files.map(\.relativePath)), [".hidden.txt", "visible.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent(".hidden.txt").path),
            "Preview must not write")
        model.cancelFolderCopyFlow()
    }

    func testFolderMirrorDirectoryEnumerationReadsEmptyAndHiddenEntriesFromSearchAnchor() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("folder-sync-enumeration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let descriptor = directory.path.withCString { open($0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW) }
        guard descriptor >= 0 else { return XCTFail("Could not open the test directory with O_SEARCH") }
        let anchor = FolderCopyAnchor(descriptor, url: directory)

        XCTAssertEqual(try FolderCopyReceipt.directoryEntryNames(anchor), [])
        try Data("hidden".utf8).write(to: directory.appendingPathComponent(".hidden"))
        XCTAssertEqual(try FolderCopyReceipt.directoryEntryNames(anchor), [".hidden"])
    }

    func testFolderSynchronizationMixedDirectionsAndNestedReplaceUsesOneUndo() async throws {
        let (left, right, snapshot) = try fixture()
        try write("left original", left.appendingPathComponent("nested/a.txt"))
        try write("R", right.appendingPathComponent("nested/a.txt"))
        try write("L", left.appendingPathComponent("nested/b.txt"))
        try write("right original", right.appendingPathComponent("nested/b.txt"))
        let plan = try await plan(snapshot, ["nested/a.txt": .leftToRight, "nested/b.txt": .rightToLeft])
        XCTAssertEqual(plan.files.count, 2)
        XCTAssertTrue(plan.files.allSatisfy { $0.destinationFingerprint != nil })
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a.txt")), "R", "Preview cannot write")
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyBatchAsync(plan, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace, applyToRemaining: true) })
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a.txt")), "left original")
        XCTAssertEqual(try read(left.appendingPathComponent("nested/b.txt")), "right original")
        XCTAssertEqual(history.items.count, 1)
        try history.undo()
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a.txt")), "R")
        XCTAssertEqual(try read(left.appendingPathComponent("nested/b.txt")), "L")
    }

    func testFolderSynchronizationSkipKeepBothAndCancelBeforeWrites() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new contents", left.appendingPathComponent("nested/a.txt"))
        try write("old", right.appendingPathComponent("nested/a.txt"))
        let selected = ["nested/a.txt": FolderCopyDirection.leftToRight]
        let history = OperationHistory(), operations = SafeFileOperations(history: OperationHistory())
        try await operations.copyBatchAsync(try await plan(snapshot, selected), progress: { _ in }, resolveConflict: { _, _ in .init(choice: .skip) })
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a.txt")), "old")
        try await SafeFileOperations(history: history).copyBatchAsync(try await plan(snapshot, selected), progress: { _ in }, resolveConflict: { _, _ in .init(choice: .keepBoth) })
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a (2).txt")), "new contents")
        XCTAssertEqual(try read(right.appendingPathComponent("nested/a.txt")), "old")
        try history.undo()
        try write("missing", left.appendingPathComponent("first.txt"))
        do {
            try await operations.copyBatchAsync(try await plan(snapshot, selected.merging(["first.txt": .leftToRight]) { a, _ in a }), progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTFail("Cancel must stop before all writes")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("first.txt").path))
    }

    func testFolderSynchronizationStaleDestinationDuringConflictRequiresNewPreview() async throws {
        let (left, right, snapshot) = try fixture()
        let destination = right.appendingPathComponent("nested/a.txt")
        try write("new contents", left.appendingPathComponent("nested/a.txt")); try write("old", destination)
        let planned = try await plan(snapshot, ["nested/a.txt": .leftToRight])
        do {
            try await SafeFileOperations(history: OperationHistory()).copyBatchAsync(planned, progress: { _ in }, resolveConflict: { _, target in
                try? Data("external edit".utf8).write(to: target)
                return .init(choice: .replace)
            })
            XCTFail("Stale preview cannot authorize replacement")
        } catch let error as FolderCopyError { guard case .planChanged = error else { return XCTFail("Unexpected \(error)") } }
        XCTAssertEqual(try read(destination), "external edit")
    }

    func testFolderSynchronizationCancellationRestoresReplacedOriginalAndNewFiles() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new contents", left.appendingPathComponent("a.txt")); try write("old", right.appendingPathComponent("a.txt"))
        try write("missing", left.appendingPathComponent("z.txt"))
        let planned = try await plan(snapshot, ["a.txt": .leftToRight, "z.txt": .leftToRight])
        let history = OperationHistory()
        do {
            try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyBatchAsync(planned, progress: { _ in withUnsafeCurrentTask { $0?.cancel() } }, resolveConflict: { _, _ in .init(choice: .replace) })
            XCTFail("Cancellation must roll back")
        } catch is CancellationError {}
        XCTAssertEqual(try read(right.appendingPathComponent("a.txt")), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("z.txt").path))
        XCTAssertFalse(history.canUndo)
    }

    func testFolderSynchronizationRejectsSymlinkParentAndUnsupportedKinds() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new contents", left.appendingPathComponent("nested/a.txt")); try write("old", right.appendingPathComponent("nested/a.txt"))
        try FileManager.default.createDirectory(at: left.appendingPathComponent("dir"), withIntermediateDirectories: false)
        try write("file", left.appendingPathComponent("type"))
        try FileManager.default.createDirectory(at: right.appendingPathComponent("type"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: left.appendingPathComponent("link"), withDestinationURL: left.appendingPathComponent("nested/a.txt"))
        let planned = try await plan(snapshot, ["nested/a.txt": .leftToRight, "dir": .leftToRight, "type": .leftToRight, "link": .leftToRight, "../outside": .leftToRight])
        XCTAssertEqual(planned.files.map(\.relativePath), ["nested/a.txt"])
        XCTAssertTrue(planned.skipped.contains { $0.relativePath == "type" && $0.reason == .typeMismatch })
        let moved = right.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: right.appendingPathComponent("nested"), to: moved)
        try FileManager.default.createSymbolicLink(at: right.appendingPathComponent("nested"), withDestinationURL: moved)
        do {
            try await SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()).copyBatchAsync(planned, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) })
            XCTFail("Symlink cannot bypass preview")
        } catch {}
        XCTAssertEqual(try read(moved.appendingPathComponent("a.txt")), "old")
    }
    func testFolderSynchronizationUndoAndRollbackPreserveExternalEdits() async throws {
        let (left, right, snapshot) = try fixture()
        let source = left.appendingPathComponent("a.txt"), target = right.appendingPathComponent("a.txt")
        try write("copied", source); try write("original", target)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: source.path)
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: isolatedTrashCalls()).copyBatchAsync(try await plan(snapshot, ["a.txt": .leftToRight]),
            progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) })
        let copiedAttributes = try FileManager.default.attributesOfItem(atPath: target.path)
        try write("external user edit", target)
        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(try read(target), "external user edit")
        XCTAssertTrue(history.canUndo)
        // Recover this synthetic fixture without leaving its original in Trash.
        try write("copied", target)
        try FileManager.default.setAttributes([.modificationDate: copiedAttributes[.modificationDate]!], ofItemAtPath: target.path)
        try history.undo()
        XCTAssertEqual(try read(target), "original")
    }

    func testFolderSynchronizationStaleSourceAndMissingParentDoNotWrite() async throws {
        let (left, right, snapshot) = try fixture()
        try write("left", left.appendingPathComponent("nested/a.txt"))
        try write("R", right.appendingPathComponent("nested/a.txt"))
        let selected = try await plan(snapshot, ["nested/a.txt": .rightToLeft])
        try write("changed source", right.appendingPathComponent("nested/a.txt"))
        do {
            try await SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()).copyBatchAsync(selected, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) })
            XCTFail("Stale source must stop the whole plan")
        } catch {}
        XCTAssertEqual(try read(left.appendingPathComponent("nested/a.txt")), "left")
        try FileManager.default.createDirectory(at: left.appendingPathComponent("absent"), withIntermediateDirectories: false)
        try write("file", left.appendingPathComponent("absent/a.txt"))
        let missing = try await plan(snapshot, ["absent/a.txt": .leftToRight])
        XCTAssertTrue(missing.files.isEmpty)
        XCTAssertTrue(missing.skipped.contains { $0.relativePath == "absent/a.txt" && $0.reason == .destinationParentMissing })
    }

    func testFolderSynchronizationReplacementUsesNativeTrash() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new contents", left.appendingPathComponent("a.txt")); try write("original", right.appendingPathComponent("a.txt"))
        // The Trash call receives the backup of the replaced file; tests never use the real Trash.
        let isolated = isolatedTrashCalls(), log = TrashCallLog()
        var calls = isolated
        calls.trash = { item in
            let trashed = try isolated.trash(item)
            log.record(item: item, contents: trashed.flatMap { try? String(contentsOf: $0, encoding: .utf8) }, trashed: trashed)
            return trashed
        }
        let receipt = try await FolderCopyReceipt.execute(try await plan(snapshot, ["a.txt": .leftToRight]),
            progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) }, calls: calls)
        let entries = log.entries
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertTrue(entry.item.lastPathComponent.hasPrefix("a.txt-"), entry.item.path)
        XCTAssertFalse(entry.item.path.hasPrefix(right.path + "/"), "The backup is outside the target folder")
        XCTAssertEqual(entry.contents, "original")
        XCTAssertEqual(receipt.trashedOriginalURLs, [try XCTUnwrap(entry.trashed)])
        let trashed = try XCTUnwrap(receipt.trashedOriginalURLs.first)
        XCTAssertEqual(try read(trashed), "original")
        XCTAssertEqual(try read(right.appendingPathComponent("a.txt")), "new contents")
        try receipt.undo()
        XCTAssertEqual(try read(right.appendingPathComponent("a.txt")), "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
    }

    func testFolderSynchronizationCancellationPreservesExternalEditAndReportsOriginalRecovery() async throws {
        let (left, right, snapshot) = try fixture()
        let target = right.appendingPathComponent("a.txt")
        try write("new contents", left.appendingPathComponent("a.txt")); try write("original", target)
        try write("missing", left.appendingPathComponent("z.txt"))
        let cancellation = ComparisonCancellationTrigger()
        cancellation.install { withUnsafeCurrentTask { $0?.cancel() } }
        do {
            try await SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()).copyBatchAsync(try await plan(snapshot, ["a.txt": .leftToRight, "z.txt": .leftToRight]),
                progress: { progress in
                    guard progress.completed == 1 else { return }
                    try? Data("external edit".utf8).write(to: target)
                    cancellation.cancel()
                }, resolveConflict: { _, _ in .init(choice: .replace) })
            XCTFail("Cancellation cannot delete an external edit")
        } catch let error as FolderCopyError {
            guard case .rollbackFailed(let recovery) = error else { return XCTFail("Unexpected \(error)") }
            XCTAssertTrue(cancellation.wasTriggered, "The external edit must happen after the first file is published")
            XCTAssertEqual(try read(target), "external edit")
            XCTAssertEqual(try read(recovery), "original")
            XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("z.txt").path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: right.path).contains { $0.hasPrefix(".range-commander-copy-") })
            // This is the exact synthetic backup produced by this test, not user Trash.
            try FileManager.default.removeItem(at: recovery)
            _ = recovery.deletingLastPathComponent().path.withCString { rmdir($0) }
        }
    }

    func testFolderSynchronizationReadOnlySourceDirectoriesRemainWritableAndUndoable() async throws {
        let (left, right, snapshot) = try fixture()
        let sourceTree = left.appendingPathComponent("restricted", isDirectory: true)
        let nested = sourceTree.appendingPathComponent("nested", isDirectory: true)
        let empty = nested.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try write("copied from a read-only directory", nested.appendingPathComponent("sample.txt"))
        XCTAssertEqual(chmod(nested.path, 0o555), 0)
        XCTAssertEqual(chmod(sourceTree.path, 0o555), 0)

        let updateSnapshot = FolderComparisonSnapshot(
            leftTabID: snapshot.leftTabID,
            leftRoot: snapshot.leftRoot,
            rightTabID: snapshot.rightTabID,
            rightRoot: snapshot.rightRoot,
            includeHiddenEntries: true,
            compareFileContents: true
        )
        let comparison = try await FolderComparisonService().compare(updateSnapshot)
        let plan = try FolderCopyService().makeUpdatePlan(from: comparison, direction: .leftToRight)
        let receipt = try await FolderCopyReceipt.execute(plan, progress: { _ in }, resolveConflict: nil)
        let destinationTree = right.appendingPathComponent("restricted", isDirectory: true)
        var topInfo = stat(), nestedInfo = stat()
        XCTAssertEqual(lstat(destinationTree.path, &topInfo), 0)
        XCTAssertEqual(lstat(destinationTree.appendingPathComponent("nested").path, &nestedInfo), 0)
        XCTAssertEqual(topInfo.st_mode & 0o700, 0o700)
        XCTAssertEqual(nestedInfo.st_mode & 0o700, 0o700)
        XCTAssertEqual(try read(destinationTree.appendingPathComponent("nested/sample.txt")), "copied from a read-only directory")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationTree.appendingPathComponent("nested/empty").path))

        try receipt.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationTree.path))
    }

    func testFolderSynchronizationRejectsRetargetedCreatedDirectoryBeforePublishingChildren() async throws {
        let (left, right, snapshot) = try fixture()
        let sourceDirectory = left.appendingPathComponent("new/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try write("must not be published", sourceDirectory.appendingPathComponent("sample.txt"))
        let outside = right.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try write("preserve external content", outside.appendingPathComponent("marker.txt"))
        let moved = right.appendingPathComponent("moved-created-directory", isDirectory: true)
        let retarget = ComparisonCancellationTrigger()
        retarget.install {}

        let updateSnapshot = FolderComparisonSnapshot(
            leftTabID: snapshot.leftTabID,
            leftRoot: snapshot.leftRoot,
            rightTabID: snapshot.rightTabID,
            rightRoot: snapshot.rightRoot,
            includeHiddenEntries: true,
            compareFileContents: true
        )
        let comparison = try await FolderComparisonService().compare(updateSnapshot)
        let plan = try FolderCopyService().makeUpdatePlan(from: comparison, direction: .leftToRight)
        do {
            _ = try await FolderCopyReceipt.execute(plan, progress: { progress in
                guard progress.completed == 1, !retarget.wasTriggered else { return }
                do {
                    try FileManager.default.moveItem(at: right.appendingPathComponent("new"), to: moved)
                    try FileManager.default.createSymbolicLink(
                        at: right.appendingPathComponent("new"),
                        withDestinationURL: outside
                    )
                    retarget.cancel()
                } catch {
                    XCTFail("Could not install deterministic destination retarget: \(error)")
                }
            }, resolveConflict: nil)
            XCTFail("Retargeting a created destination directory must abort publication")
        } catch let error as FolderCopyError {
            switch error {
            case .destinationChanged, .rollbackFailed:
                break
            default:
                XCTFail("Unexpected error after destination retarget: \(error)")
            }
        }

        XCTAssertTrue(retarget.wasTriggered)
        XCTAssertEqual(try read(outside.appendingPathComponent("marker.txt")), "preserve external content")
        let retargetedPath = right.appendingPathComponent("new")
        var retargetedInfo = stat()
        XCTAssertEqual(lstat(retargetedPath.path, &retargetedInfo), 0)
        XCTAssertEqual(retargetedInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("nested/sample.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent("nested/sample.txt").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: outside.path).contains {
            $0.hasPrefix(".range-commander-copy-")
        })
    }

    func testFolderMirrorCopiesHiddenAndEmptyEntriesQuarantinesExtrasAndUndoRestoresDestination() async throws {
        let (left, right, snapshot) = try fixture()
        let commonSource = left.appendingPathComponent("nested/value.txt")
        let commonTarget = right.appendingPathComponent("nested/value.txt")
        try write("new", commonSource)
        try write("old", commonTarget)
        let sharedDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: sharedDate], ofItemAtPath: commonSource.path)
        try FileManager.default.setAttributes([.modificationDate: sharedDate], ofItemAtPath: commonTarget.path)
        try write("hidden", left.appendingPathComponent(".hidden.txt"))
        try FileManager.default.createDirectory(at: left.appendingPathComponent("empty/deeper", isDirectory: true), withIntermediateDirectories: true)
        let extra = right.appendingPathComponent("obsolete/nested/keep.txt")
        try FileManager.default.createDirectory(at: extra.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write("preserve for undo", extra)

        let mirror = try await mirrorPlan(snapshot)
        XCTAssertTrue(mirror.isMirror)
        XCTAssertTrue(mirror.rightTreeSnapshot.entries.keys.contains("obsolete"))
        XCTAssertTrue(mirror.rightTreeSnapshot.entries.keys.contains("obsolete/nested"))
        XCTAssertTrue(mirror.rightTreeSnapshot.entries.keys.contains("obsolete/nested/keep.txt"))
        XCTAssertEqual(mirror.mirrorQuarantines.map(\.relativePath), ["nested/value.txt", "obsolete"])
        let tempAlias = URL(fileURLWithPath: "/var/folders/rc-sync-fixture", isDirectory: true)
        XCTAssertEqual(FileDropPlanner.physicalSystemAliasURL(tempAlias).path, "/private/var/folders/rc-sync-fixture")
        let stagingHook = ComparisonCancellationTrigger()
        stagingHook.install {}
        let journalStore = try mirrorJournalStore(for: snapshot)
        let receipt = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil,
            mirrorFault: { point in
                if point == "stagingRootCreatedBeforeJournal" { stagingHook.cancel() }
            }, mirrorJournalStore: journalStore)
        XCTAssertTrue(stagingHook.wasTriggered, "Mirror must reach the sibling staging setup before proceeding")

        XCTAssertEqual(try read(commonTarget), "new", "Equal size and modification time do not hide content changes")
        XCTAssertEqual(try read(right.appendingPathComponent(".hidden.txt")), "hidden")
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("empty/deeper").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("obsolete").path))
        let quarantine = try XCTUnwrap(receipt.mirrorQuarantine)
        XCTAssertEqual(try mirrorQuarantines(beside: right), [quarantine.url.lastPathComponent],
                       "The quarantine stays beside the destination after the mirror")
        let kept = try FileManager.default.subpathsOfDirectory(atPath: quarantine.url.path)
            .filter { $0.hasSuffix("nested/keep.txt") }
        XCTAssertEqual(kept.count, 1, "The removed subtree is in the quarantine: \(kept)")
        XCTAssertEqual(try kept.first.map { try read(quarantine.url.appending(path: $0)) }, "preserve for undo")
        try receipt.undo()

        XCTAssertEqual(try read(commonTarget), "old")
        XCTAssertEqual(try read(extra), "preserve for undo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent(".hidden.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("empty").path))
        XCTAssertEqual(try mirrorQuarantines(beside: right), [], "Rollback removes the quarantine beside the destination")
    }

    func testFolderMirrorRecoversRenameCompletedBeforeJournalResult() async throws {
        let (left, right, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try write("payload", left.appendingPathComponent("new/file.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "renamedBeforePublishedResult" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected deterministic crash after directory rename")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first { $0.destinationRoot.standardizedFileURL.path == right.standardizedFileURL.path })
        let stagedDirectory = try XCTUnwrap(journal.operations.first { $0.kind == .stageDirectory })
        let directoryPublication = try XCTUnwrap(journal.operations.first { $0.kind == .publishDirectory })
        XCTAssertEqual(stagedDirectory.phase, .prepared)
        XCTAssertEqual(directoryPublication.phase, .prepared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: stagedDirectory.fromRelativePath).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore, fault: { point in
            if point == "reversedAfterRename" { throw FolderMirrorSimulatedCrash(point: point) }
        })) { error in
            XCTAssertTrue(error is FolderMirrorSimulatedCrash)
        }
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertEqual(try mirrorQuarantines(beside: right), [], "Rollback removes the quarantine beside the destination")
    }

    func testFolderMirrorKeepsPreparedStagePendingWhenPublicationReverseFails() async throws {
        let (left, right, snapshot) = try fixture()
        let source = left.appendingPathComponent("nested/file.txt")
        let target = right.appendingPathComponent("nested/file.txt")
        try write("payload", source)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil,
                mirrorFault: { point in
                    if point == "renamedBeforePublishedResult" { throw FolderMirrorSimulatedCrash(point: point) }
                }, mirrorJournalStore: journalStore)
            XCTFail("Expected the forward publication to stop before journaling its result")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let stage = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        let publication = try XCTUnwrap(journal.operations.first { $0.kind == .publishFile })
        let stagedURL = journal.stagingRoot.appending(path: stage.fromRelativePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(try read(target), "payload")

        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore, fault: { point in
            if point == "beforeReverseRename" {
                throw NSError(domain: "FolderMirrorReverseRenameTest", code: 1)
            }
        })) { error in
            guard case FolderCopyError.rollbackFailed(_) = error else {
                return XCTFail("Expected a recoverable reverse-rename failure, got \(error)")
            }
        }

        let interrupted = try journalStore.load(journal.id)
        XCTAssertEqual(try XCTUnwrap(interrupted.operations.first { $0.id == stage.id }).phase, .prepared)
        XCTAssertEqual(try XCTUnwrap(interrupted.operations.first { $0.id == publication.id }).phase, .prepared)
        XCTAssertEqual(try read(target), "payload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.stagingRoot.path))

        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorRecoversFilePublicationAfterForwardRenameBeforeJournalResult() async throws {
        let (left, right, snapshot) = try fixture()
        let source = left.appendingPathComponent("nested/file.txt")
        let target = right.appendingPathComponent("nested/file.txt")
        try write("payload", source)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "renamedBeforePublishedResult" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected crash after publishing the file but before journaling the result")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        let publication = try XCTUnwrap(journal.operations.first { $0.kind == .publishFile })
        XCTAssertEqual(staged.phase, .prepared)
        XCTAssertEqual(publication.phase, .prepared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: staged.fromRelativePath).path))
        XCTAssertEqual(try read(target), "payload")

        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorRecoversPublishedFileAndDirectoryWithMissingStage() async throws {
        do {
            let (left, right, snapshot) = try fixture()
            let target = right.appendingPathComponent("nested/file.txt")
            try write("payload", left.appendingPathComponent("nested/file.txt"))
            let mirror = try await mirrorPlan(snapshot)
            let journalStore = try mirrorJournalStore(for: snapshot)
            do {
                _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                    if point == "publishedAfterJournalUpdate.publishFile" {
                        throw FolderMirrorSimulatedCrash(point: point)
                    }
                }, mirrorJournalStore: journalStore)
                XCTFail("Expected crash after journaling file publication")
            } catch is FolderMirrorSimulatedCrash {}

            let journal = try XCTUnwrap(try journalStore.active().first)
            let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
            let publication = try XCTUnwrap(journal.operations.first { $0.kind == .publishFile })
            XCTAssertEqual(publication.phase, .published)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: staged.fromRelativePath).path))
            XCTAssertEqual(try read(target), "payload")
            try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
            XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        }

        do {
            let (left, right, snapshot) = try fixture()
            let sourceDirectory = left.appendingPathComponent("created", isDirectory: true)
            let targetDirectory = right.appendingPathComponent("created", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
            let mirror = try await mirrorPlan(snapshot)
            let journalStore = try mirrorJournalStore(for: snapshot)
            do {
                _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                    if point == "publishedAfterJournalUpdate.publishDirectory" {
                        throw FolderMirrorSimulatedCrash(point: point)
                    }
                }, mirrorJournalStore: journalStore)
                XCTFail("Expected crash after journaling directory publication")
            } catch is FolderMirrorSimulatedCrash {}

            let journal = try XCTUnwrap(try journalStore.active().first)
            let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageDirectory })
            let publication = try XCTUnwrap(journal.operations.first { $0.kind == .publishDirectory })
            XCTAssertEqual(publication.phase, .published)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: staged.fromRelativePath).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: targetDirectory.path))
            try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
            XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
            XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        }
    }

    func testFolderMirrorRejectsMissingPublishedPayloadFingerprintMismatchWithoutMutation() async throws {
        let (left, right, snapshot) = try fixture()
        let source = left.appendingPathComponent("nested/file.txt")
        let target = right.appendingPathComponent("nested/file.txt")
        try write("payload", source)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "renamedBeforePublishedResult" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected crash after forward file rename")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: staged.fromRelativePath).path))
        try write("external replacement", target)
        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)) { error in
            guard case FolderCopyError.rollbackFailed(_) = error else {
                return XCTFail("Expected fingerprint mismatch to block recovery, got \(error)")
            }
        }
        XCTAssertEqual(try read(target), "external replacement")
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
        XCTAssertEqual(try journalStore.load(journal.id).phase, .active)
    }

    func testFolderMirrorRecoversPreparedPublicationWithPayloadStillStaged() async throws {
        let (left, right, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try write("payload", left.appendingPathComponent("new/file.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "preparedBeforeRename.publishFile" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected simulated crash with file payload staged")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let stagedFile = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        let pendingFilePublication = try XCTUnwrap(journal.operations.first { $0.kind == .publishFile })
        XCTAssertEqual(pendingFilePublication.phase, .prepared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.stagingRoot.appending(path: stagedFile.fromRelativePath).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertEqual(try mirrorQuarantines(beside: right), [], "Rollback removes the quarantine beside the destination")
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorPreparedPublicationPreservesUnexpectedDirectoryChildBeforeRollback() async throws {
        let (left, right, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try write("payload", left.appendingPathComponent("new/file.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "preparedBeforeRename.publishFile" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected simulated crash with file payload staged")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let stagedFile = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        let stagedURL = journal.stagingRoot.appending(path: stagedFile.fromRelativePath)
        let unexpectedURL = right.appendingPathComponent("new/unexpected.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        try write("user data", unexpectedURL)

        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)) { error in
            guard case FolderCopyError.rollbackFailed(_) = error else {
                return XCTFail("Expected recoverable rollback conflict, got \(error)")
            }
        }
        XCTAssertEqual(try read(unexpectedURL), "user data")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertEqual(try journalStore.load(journal.id).phase, .active)

        try FileManager.default.removeItem(at: unexpectedURL)
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorRecoveryResumesAfterStagedPayloadRemovalWhileRestoringReplacement() async throws {
        let (left, right, snapshot) = try fixture()
        try write("preserved", left.appendingPathComponent("keep.txt"))
        try write("preserved", right.appendingPathComponent("keep.txt"))
        let source = left.appendingPathComponent("nested/value.txt")
        let target = right.appendingPathComponent("nested/value.txt")
        try write("replacement", source)
        try write("original", target)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "preparedBeforeRename.publishFile" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected simulated crash with file payload staged")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let stagedFile = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        let stagedURL = journal.stagingRoot.appending(path: stagedFile.fromRelativePath)
        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore, fault: { point in
            if point == "stageRemovedBeforeJournalUpdate.stageFile" {
                throw FolderMirrorSimulatedCrash(point: point)
            }
        })) { error in
            XCTAssertTrue(error is FolderMirrorSimulatedCrash)
        }

        let interrupted = try journalStore.load(journal.id)
        let interruptedStage = try XCTUnwrap(interrupted.operations.first { $0.id == stagedFile.id })
        let pairedPublication = try XCTUnwrap(interrupted.operations.first {
            $0.kind == .publishFile && $0.fromRelativePath == stagedFile.fromRelativePath
        })
        XCTAssertEqual(interruptedStage.phase, .cleanupStarted)
        XCTAssertEqual(pairedPublication.phase, .reversed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(try read(target), "original", "The quarantined destination must be restored before stage cleanup")
        XCTAssertEqual(try read(right.appendingPathComponent("keep.txt")), "preserved")

        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
        XCTAssertEqual(try read(target), "original")
        XCTAssertEqual(try read(right.appendingPathComponent("keep.txt")), "preserved")
        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorRecoveryResumesStageOnlyCleanupAfterUnlink() async throws {
        let (left, right, snapshot) = try fixture()
        try write("payload", left.appendingPathComponent("staged.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "stagePreparedBeforePublication" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected a prepared stage without a publication record")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        XCTAssertFalse(journal.operations.contains { $0.kind == .publishFile })
        let stagedURL = journal.stagingRoot.appending(path: staged.fromRelativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore, fault: { point in
            if point == "stageRemovedBeforeJournalUpdate.stageFile" {
                throw FolderMirrorSimulatedCrash(point: point)
            }
        })) { error in
            XCTAssertTrue(error is FolderMirrorSimulatedCrash)
        }

        let interrupted = try journalStore.load(journal.id)
        XCTAssertEqual(try XCTUnwrap(interrupted.operations.first { $0.id == staged.id }).phase, .cleanupStarted)
        XCTAssertFalse(interrupted.operations.contains { $0.kind == .publishFile })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("staged.txt").path))
        try FolderCopyReceipt.rollbackMirror(interrupted, store: journalStore)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
    }

    func testFolderMirrorRejectsMissingPreparedStageWithoutCleanupPhase() async throws {
        let (left, _, snapshot) = try fixture()
        try write("payload", left.appendingPathComponent("staged.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "stagePreparedBeforePublication" { throw FolderMirrorSimulatedCrash(point: point) }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected a prepared stage without a publication record")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first)
        let staged = try XCTUnwrap(journal.operations.first { $0.kind == .stageFile })
        XCTAssertEqual(staged.phase, .prepared)
        XCTAssertFalse(journal.operations.contains { $0.kind == .publishFile })
        let stagedURL = journal.stagingRoot.appending(path: staged.fromRelativePath)
        try FileManager.default.removeItem(at: stagedURL)

        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)) { error in
            guard case FolderCopyError.rollbackFailed(_) = error else {
                return XCTFail("Expected missing prepared stage to be rejected, got \(error)")
            }
        }
        XCTAssertEqual(try journalStore.load(journal.id).phase, .active)
        XCTAssertEqual(try XCTUnwrap(journalStore.load(journal.id).operations.first { $0.id == staged.id }).phase, .prepared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.stagingRoot.path))
    }

    func testFolderMirrorOrdinaryFailureRollsBackWithInjectedJournalStore() async throws {
        let (left, _, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        let injectedError = NSError(domain: "MirrorTest", code: 17)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "renamedBeforePublishedResult" { throw injectedError }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected injected failure")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, injectedError.domain)
            XCTAssertEqual(error.code, injectedError.code)
        }
        let completed = try XCTUnwrap(try storedMirrorJournals(for: snapshot).first { $0.phase == .rolledBack })
        XCTAssertEqual(completed.phase, .rolledBack)
    }

    func testFolderMirrorQuarantineSwapPreservesReplacementAndIsRecoverable() async throws {
        let (_, right, snapshot) = try fixture()
        let extra = right.appendingPathComponent("extra.txt")
        let saved = right.appendingPathComponent("user-saved-original.txt")
        try write("original", extra)
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                guard point == "quarantineBeforeRename" else { return }
                try FileManager.default.moveItem(at: extra, to: saved)
                try Data("replacement".utf8).write(to: extra)
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected quarantine race conflict")
        } catch let error as FolderCopyError {
            guard case .destinationChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try read(extra), "replacement")
        XCTAssertEqual(try read(saved), "original")
        XCTAssertEqual(try mirrorQuarantines(beside: right), [], "Rollback removes the quarantine beside the destination")
        let journal = try XCTUnwrap(try storedMirrorJournals(for: snapshot).first { $0.phase == .rolledBack })
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertEqual(try read(extra), "replacement", "Repeated recovery must not overwrite or remove the replacement")
    }

    func testFolderMirrorRollbackPreservesExternalChildAndCanResumeAfterItIsRemoved() async throws {
        let (left, right, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try write("payload", left.appendingPathComponent("new/file.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                guard point == "renamedBeforePublishedResult" else { return }
                try Data("external".utf8).write(to: right.appendingPathComponent("new/external.txt"))
                throw FolderMirrorSimulatedCrash(point: point)
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected deterministic crash after injecting an external child")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first { $0.destinationRoot.standardizedFileURL.path == right.standardizedFileURL.path })
        XCTAssertThrowsError(try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)) { error in
            guard case FolderCopyError.rollbackFailed(_) = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try read(right.appendingPathComponent("new/external.txt")), "external")
        try FileManager.default.removeItem(at: right.appendingPathComponent("new/external.txt"))
        try FolderCopyReceipt.rollbackMirror(journal, store: journalStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false
        var value: Bool {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    func testRollbackMirrorRecoveryRunsOffMainActorAndHoldsMutationBusy() async throws {
        let (left, right, snapshot) = try fixture()
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try write("payload", left.appendingPathComponent("new/file.txt"))
        let mirror = try await mirrorPlan(snapshot)
        let journalStore = try mirrorJournalStore(for: snapshot)
        do {
            _ = try await FolderCopyReceipt.execute(mirror, progress: { _ in }, resolveConflict: nil, mirrorFault: { point in
                if point == "renamedBeforePublishedResult" {
                    throw FolderMirrorSimulatedCrash(point: point)
                }
            }, mirrorJournalStore: journalStore)
            XCTFail("Expected deterministic crash")
        } catch is FolderMirrorSimulatedCrash {}

        let journal = try XCTUnwrap(try journalStore.active().first { $0.destinationRoot.standardizedFileURL.path == right.standardizedFileURL.path })
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults())
        let started = LockedFlag()
        let release = DispatchSemaphore(value: 0)
        let ranOffMainActor = LockedFlag()
        model.mirrorRecoveryRollbackRunner = { record in
            ranOffMainActor.value = !Thread.isMainThread
            started.value = true
            release.wait()
            try FolderCopyReceipt.rollbackMirror(record, store: journalStore)
        }
        model.mirrorRecoveryJournal = journal
        model.rollbackMirrorRecovery()

        XCTAssertNil(model.mirrorRecoveryJournal)
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertFalse(model.guardMutationAvailable())
        try await waitUntil("mirror recovery rollback worker to start") { started.value }
        XCTAssertTrue(model.isMutationBusy)
        release.signal()

        try await waitUntil("mirror recovery rollback to finish") { !model.isMutationBusy }
        XCTAssertTrue(ranOffMainActor.value)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .rolledBack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
    }

    func testRollbackMirrorRecoveryRejectsWhenMutationBusyWithoutDiscardingJournal() async throws {
        let (_, right, snapshot) = try fixture()
        let journalStore = try mirrorJournalStore(for: snapshot)
        let journal = try activeMirrorJournal(right, staging: right.appendingPathComponent(".stage"))
        try journalStore.create(journal)

        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults())
        let didRun = LockedFlag()
        model.mirrorRecoveryRollbackRunner = { _ in
            didRun.value = true
        }
        model.isChangingPermissions = true
        model.mirrorRecoveryJournal = journal

        model.rollbackMirrorRecovery()

        XCTAssertFalse(didRun.value)
        XCTAssertEqual(model.mirrorRecoveryJournal?.id, journal.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try journalStore.load(journal.id).phase, .active)
    }

    func testFolderMirrorJournalStoreWriteCleansUpTemporaryFileOnFailure() throws {
        let (_, destination, snapshot) = try fixture()
        let directory = snapshot.leftRoot.deletingLastPathComponent().appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let store = try FolderMirrorJournalStore(directory: directory)
        let journal = try activeMirrorJournal(destination, staging: destination.appendingPathComponent(".stage"))

        // Create a directory at the target JSON path so Darwin.rename fails with EISDIR.
        let blockingDirectory = directory.appendingPathComponent("\(journal.id.uuidString).json", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDirectory, withIntermediateDirectories: false)

        XCTAssertThrowsError(try store.create(journal))
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(entries.contains { $0.hasSuffix(".tmp") }, "Temporary .tmp files must be cleaned up on write failure: \(entries)")
    }

    // MARK: - Quarantine lifecycle and refusals (#188)

    func testFolderMirrorRefusesSymbolicLinksNamingTheFirstOneBeforeConsent() async throws {
        let (left, _, snapshot) = try fixture()
        try write("target", left.appendingPathComponent("file.txt"))
        try FileManager.default.createDirectory(at: left.appendingPathComponent("b"), withIntermediateDirectories: false)
        let links = ["m-link", "b/z-link", "b/a-link", "c-link", "zz-link", "nested/link"] + (0..<10).map { "x\($0)-link" }
        for path in links {
            try FileManager.default.createSymbolicLink(atPath: left.appending(path: path).path, withDestinationPath: "file.txt")
        }
        let refused = try await mirrorRefusal(snapshot)
        XCTAssertEqual(refused?.0, .symbolicLink)
        XCTAssertEqual(refused?.1, left.appending(path: "b/a-link").path, "The first link by sorted path is named")
    }

    func testFolderMirrorRefusalsNameTheirCauseAndPathBeforeConsent() async throws {
        let (left, right, snapshot) = try fixture()
        let fifo = left.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let special = try await mirrorRefusal(snapshot)
        XCTAssertEqual(special?.0, .specialItem)
        XCTAssertEqual(special?.1, fifo.path)
        try FileManager.default.removeItem(at: fifo)

        let working = right.appendingPathComponent("nested/.range-commander-copy-backup")
        try FileManager.default.createDirectory(at: working.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try write("data", working.appendingPathComponent("inner/item.txt"))
        let appFolder = try await mirrorRefusal(snapshot)
        XCTAssertEqual(appFolder?.0, .appFolder)
        XCTAssertEqual(appFolder?.1, working.path)
        try FileManager.default.removeItem(at: working)

        // No disk image: the scanned manifest reports another device for one folder.
        let result = try await FolderComparisonService().compare(mirrorManifest(snapshot))
        let nested = try XCTUnwrap(result.leftTree.entries["nested"])
        let f = nested.fingerprint
        var entries = result.leftTree.entries
        entries["nested"] = FolderComparisonEntry(relativePath: "nested", type: .directory, size: nested.size,
            modified: nested.modified, symbolicLinkTarget: nil,
            fingerprint: FolderComparisonFingerprint(device: f.device &+ 1, inode: f.inode, mode: f.mode, size: f.size,
                modificationSeconds: f.modificationSeconds, modificationNanoseconds: f.modificationNanoseconds,
                changeSeconds: f.changeSeconds, changeNanoseconds: f.changeNanoseconds),
            contentDigest: nested.contentDigest)
        let mounted = FolderComparisonResult(snapshot: result.snapshot, differences: result.differences,
            leftTree: FolderComparisonTreeSnapshot(rootFingerprint: result.leftTree.rootFingerprint, entries: entries),
            rightTree: result.rightTree)
        XCTAssertThrowsError(try FolderCopyService().makeMirrorPlan(from: mounted, direction: .leftToRight)) { error in
            let refused = self.refusal(error)
            XCTAssertEqual(refused?.0, .nestedVolume)
            XCTAssertEqual(refused?.1, left.appendingPathComponent("nested").path)
        }
    }

    func testFolderMirrorRefusesAVolumeRootDestinationWhilePlanning() async throws {
        let (left, _, snapshot) = try fixture()
        // Read-only: only the plan is made, nothing is written to the volume.
        let volumeRoot = URL(fileURLWithPath: "/System/Volumes/VM", isDirectory: true)
        var rootInfo = stat(), parentInfo = stat()
        guard lstat(volumeRoot.path, &rootInfo) == 0, lstat("/System/Volumes", &parentInfo) == 0,
              rootInfo.st_dev != parentInfo.st_dev else { throw XCTSkip("No separately mounted system volume") }
        let result = try await FolderComparisonService().compare(mirrorManifest(snapshot))
        let manifest = FolderComparisonSnapshot(leftTabID: snapshot.leftTabID, leftRoot: left,
            rightTabID: snapshot.rightTabID, rightRoot: volumeRoot, includeHiddenEntries: true, compareFileContents: true)
        let volume = FolderComparisonResult(snapshot: manifest, differences: [], leftTree: result.leftTree,
            rightTree: FolderComparisonTreeSnapshot(rootFingerprint: FolderCopyService.fingerprint(rootInfo), entries: [:]))
        XCTAssertThrowsError(try FolderCopyService().makeMirrorPlan(from: volume, direction: .leftToRight)) { error in
            let refused = self.refusal(error)
            XCTAssertEqual(refused?.0, .volumeRoot)
            XCTAssertEqual(refused?.1, volumeRoot.path)
        }
    }

    func testFinishedMirrorQuarantineDoesNotBlockLaterMirrorsOfItsParent() async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("folder-sync-parent-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let outer = base.appendingPathComponent("outer"), other = base.appendingPathComponent("other")
        let left = outer.appendingPathComponent("left"), right = outer.appendingPathComponent("right")
        for folder in [left, right, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let journals = try FolderMirrorJournalStore(directory: base.appendingPathComponent("journals", isDirectory: true))
        try write("kept", left.appendingPathComponent("kept.txt"))
        try write("removed", right.appendingPathComponent("removed.txt"))
        let inner = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right)
        let first = try await FolderCopyReceipt.execute(try await mirrorPlan(inner, journals: journals),
            progress: { _ in }, resolveConflict: nil, mirrorJournalStore: journals)
        let quarantine = try XCTUnwrap(first.mirrorQuarantine)
        XCTAssertEqual(try mirrorQuarantines(beside: right), [quarantine.url.lastPathComponent])

        // In the source, the finished quarantine is neither a reason to refuse nor copied.
        let outward = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: outer, rightTabID: UUID(), rightRoot: other)
        _ = try await FolderCopyReceipt.execute(try await mirrorPlan(outward, journals: journals),
            progress: { _ in }, resolveConflict: nil, mirrorJournalStore: journals)
        XCTAssertEqual(try read(other.appending(path: "left/kept.txt")), "kept")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path).filter { $0.hasPrefix(".range-commander-") }, [])

        // In the destination, it stays where it is, with its identity and contents.
        try write("new", other.appendingPathComponent("new.txt"))
        let inward = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: other, rightTabID: UUID(), rightRoot: outer)
        let back = try await mirrorPlan(inward, journals: journals)
        XCTAssertEqual(back.mirrorQuarantines.map(\.relativePath), [])
        _ = try await FolderCopyReceipt.execute(back, progress: { _ in }, resolveConflict: nil, mirrorJournalStore: journals)
        XCTAssertEqual(try read(outer.appendingPathComponent("new.txt")), "new")
        var info = stat()
        XCTAssertEqual(lstat(quarantine.url.path, &info), 0)
        XCTAssertEqual(FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)), quarantine.identity)
        let removed = try FileManager.default.subpathsOfDirectory(atPath: quarantine.url.path).filter { !$0.contains("/") }
        XCTAssertEqual(try removed.map { try read(quarantine.url.appending(path: $0)) }, ["removed"])
        try first.undo()
        XCTAssertEqual(try read(right.appendingPathComponent("removed.txt")), "removed", "The first mirror can still be undone")
        XCTAssertEqual(try mirrorQuarantines(beside: right), [])

        // A working folder without a record, or of an unfinished mirror, is still refused with its path.
        let activeID = UUID()
        let unfinished = outer.appendingPathComponent(".range-commander-mirror-\(activeID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: false)
        let unknown = try await mirrorRefusal(outward, journals: journals)
        XCTAssertEqual(unknown?.0, .appFolder)
        XCTAssertEqual(unknown?.1, unfinished.path)
        XCTAssertEqual(lstat(unfinished.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        try journals.create(FolderMirrorJournal(version: 1, id: activeID, sourceRoot: left, destinationRoot: right,
            stagingRoot: unfinished, stagingIdentity: identity, destinationIdentity: identity, phase: .active, operations: []))
        let active = try await mirrorRefusal(outward, journals: journals)
        XCTAssertEqual(active?.0, .appFolder)
        XCTAssertEqual(active?.1, unfinished.path)
    }

    func testMirrorJournalScanPrunesOnlyFinishedRecordsWhoseFoldersAreGone() async throws {
        let (_, right, snapshot) = try fixture()
        let root = right.deletingLastPathComponent()
        let directory = root.appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let store = try FolderMirrorJournalStore(directory: directory)
        var info = stat()
        XCTAssertEqual(lstat(right.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        func journal(_ phase: FolderMirrorJournal.Phase, staging: URL) -> FolderMirrorJournal {
            FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: snapshot.leftRoot, destinationRoot: right,
                stagingRoot: staging, stagingIdentity: identity, destinationIdentity: identity, phase: phase, operations: [])
        }
        let present = root.appendingPathComponent(".present-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: present, withIntermediateDirectories: false)
        let gone = root.appendingPathComponent(".gone-stage", isDirectory: true)
        let mountPoint = "/Volumes/rc-detached-\(UUID().uuidString)"
        let detached = URL(fileURLWithPath: mountPoint + "/.stage", isDirectory: true)
        let records: [(journal: FolderMirrorJournal, kept: Bool)] = [
            (journal(.active, staging: gone), true),
            (journal(.committed, staging: present), true),
            (journal(.committed, staging: gone), false),
            (journal(.committed, staging: detached), true),
            (journal(.rolledBack, staging: present), false),
            (journal(.abandoned, staging: gone), false),
            (journal(.abandoned, staging: present), true),
        ]
        for record in records { try store.create(record.journal) }
        let device = identity.device
        let live = FolderMirrorJournalStore.livePathProbe
        // A detached volume: its folders are absent and the mount point's parent is another device.
        let probe: @Sendable (String) -> FolderMirrorJournalStore.PathProbe = { path in
            if path.hasPrefix(mountPoint) { return .missing }
            if path == "/Volumes" { return .exists(device: device &+ 1) }
            return live(path)
        }
        func stored() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") })
        }

        let offered = try await FolderMirrorJournalStore.scanRecoverable(directory: directory, probe: probe)
        XCTAssertEqual(offered.map(\.id), [records[0].journal.id], "The unfinished record is still offered")
        XCTAssertEqual(try stored(), Set(records.filter(\.kept).map { "\($0.journal.id.uuidString).json" }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: present.path), "Pruning only removes records")

        // A record that cannot be read is left alone and does not stop pruning.
        let unreadable = directory.appendingPathComponent("\(UUID().uuidString).json")
        try Data("not a journal".utf8).write(to: unreadable)
        let undone = journal(.rolledBack, staging: gone)
        try store.create(undone)
        store.prune(probe: probe)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.path))
        XCTAssertFalse(try stored().contains("\(undone.id.uuidString).json"))
    }

    func testRestoredQuarantineWithoutItsRecordIsRefusedAndKeepsItsItems() async throws {
        let (_, right, snapshot) = try fixture()
        let (other, _, _) = try fixture()
        try write("old", right.appendingPathComponent("extra.txt"))
        let journals = try mirrorJournalStore(for: snapshot)
        let receipt = try await FolderCopyReceipt.execute(try await mirrorPlan(snapshot, journals: journals),
            progress: { _ in }, resolveConflict: nil, mirrorJournalStore: journals)
        let quarantine = try XCTUnwrap(receipt.mirrorQuarantine)

        // Disposed of (as the Trash would move it), then the record is pruned.
        let aside = other.appendingPathComponent("trashed-quarantine")
        try FileManager.default.moveItem(at: quarantine.url, to: aside)
        journals.prune()
        XCTAssertThrowsError(try journals.load(quarantine.journalID))
        // Undo of the Trash puts it back, but its record is gone.
        try FileManager.default.moveItem(at: aside, to: quarantine.url)
        XCTAssertThrowsError(try receipt.requireMirrorUndoAvailable()) { error in
            XCTAssertEqual(error as? FolderCopyError, .mirrorUndoUnavailable(quarantine.url))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("extra.txt").path))

        // A later mirror of its parent refuses it by cause and path; nothing is lost.
        let parent = right.deletingLastPathComponent()
        let outward = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: parent, rightTabID: UUID(), rightRoot: other)
        let refused = try await mirrorRefusal(outward, journals: journals)
        XCTAssertEqual(refused?.0, .appFolder)
        XCTAssertEqual(refused?.1, parent.appendingPathComponent(quarantine.url.lastPathComponent).path)
        let kept = try FileManager.default.subpathsOfDirectory(atPath: quarantine.url.path).filter { !$0.contains("/") }
        XCTAssertEqual(try kept.map { try read(quarantine.url.appending(path: $0)) }, ["old"])
    }

    func testFinishedMirrorRowShowsItsQuarantineAndTrashesOnlyThatFolder() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new", left.appendingPathComponent("file.txt"))
        try write("old", right.appendingPathComponent("extra.txt"))
        let log = TrashCallLog(), isolated = isolatedTrashCalls()
        var calls = isolated
        calls.trash = { item in
            let trashed = try isolated.trash(item)
            log.record(item: item, contents: nil, trashed: trashed)
            return trashed
        }
        calls.mirrorJournalDirectory = snapshot.leftRoot.deletingLastPathComponent()
            .appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults(), fileOperationCalls: calls)
        model.startFileOperation(QueuedFileOperation(copyBatchPlan: try await mirrorPlan(snapshot)))
        try await waitUntil("mirror to finish") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        let row = try XCTUnwrap(model.completedTransfers.last)
        let quarantine = try XCTUnwrap(row.mirrorQuarantine, "The mirror row names where the removed items are")
        XCTAssertTrue(row.retainUntilDismissed, "The row stays until the user dismisses it")
        XCTAssertEqual(try mirrorQuarantines(beside: right), [quarantine.url.lastPathComponent])
        let mirrorOrigin = try XCTUnwrap(row.originTransferID)

        // Another folder at the quarantine's path is refused, and nothing reaches the Trash.
        let saved = right.deletingLastPathComponent().appendingPathComponent("saved-quarantine")
        try FileManager.default.moveItem(at: quarantine.url, to: saved)
        try FileManager.default.createDirectory(at: quarantine.url, withIntermediateDirectories: false)
        model.trashMirrorQuarantine(transferID: row.id)
        try await waitUntil("refused disposal") { !model.isMutationBusy && model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, FolderCopyError.mirrorQuarantineChanged(quarantine.url).localizedDescription)
        XCTAssertTrue(log.entries.isEmpty, "Nothing reached the Trash")
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.url.path))
        XCTAssertEqual(model.completedTransfers.first { $0.id == row.id }?.mirrorQuarantine, quarantine,
                       "A refused disposal keeps offering the quarantine")
        try FileManager.default.removeItem(at: quarantine.url)
        try FileManager.default.moveItem(at: saved, to: quarantine.url)
        model.errorMessage = nil

        // The quarantine goes to the (isolated) Trash as the tracked, undoable Trash operation.
        model.trashMirrorQuarantine(transferID: row.id)
        XCTAssertTrue(model.isMutationBusy, "Disposal runs as the tracked Trash operation")
        XCTAssertEqual(model.mutationState?.progress.kind.title, L10n.string("mutation.trash"))
        try await waitUntil("disposal to finish") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        func canonical(_ url: URL) -> String {
            url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        }
        XCTAssertEqual(log.entries.map { canonical($0.item) }, [canonical(quarantine.url)])
        let trashed = try XCTUnwrap(log.entries.first?.trashed)
        XCTAssertEqual(try mirrorQuarantines(beside: right), [])
        let disposedRow = try XCTUnwrap(model.completedTransfers.first { $0.id == row.id })
        XCTAssertNil(disposedRow.mirrorQuarantine, "The row no longer names or offers a quarantine that is in the Trash")
        let extra = try FileManager.default.subpathsOfDirectory(atPath: trashed.path).filter { !$0.contains("/") }
        XCTAssertEqual(try extra.map { try read(trashed.appending(path: $0)) }, ["old"])

        // Undo of the mirror now stops before any change, says why, and stays available.
        model.undo(originTransferID: mirrorOrigin)
        try await waitUntil("refused mirror undo") { !model.isMutationBusy }
        XCTAssertEqual(model.errorMessage, FolderCopyError.mirrorUndoUnavailable(quarantine.url).localizedDescription)
        XCTAssertEqual(try read(right.appendingPathComponent("file.txt")), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("extra.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path))
        XCTAssertTrue(model.history.canUndo(originTransferID: mirrorOrigin))
        model.errorMessage = nil

        // Undoing the Trash brings the quarantine back; then the mirror can be undone.
        model.undo()
        try await waitUntil("trash undo") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try mirrorQuarantines(beside: right), [quarantine.url.lastPathComponent])
        model.undo(originTransferID: mirrorOrigin)
        try await waitUntil("mirror undo") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try read(right.appendingPathComponent("extra.txt")), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("file.txt").path))
        XCTAssertEqual(try mirrorQuarantines(beside: right), [])
    }

    func testUndoneMirrorRowNoLongerNamesItsQuarantine() async throws {
        let (left, right, snapshot) = try fixture()
        try write("new", left.appendingPathComponent("file.txt"))
        try write("old", right.appendingPathComponent("extra.txt"))
        let log = TrashCallLog(), isolated = isolatedTrashCalls()
        var calls = isolated
        calls.trash = { item in
            let trashed = try isolated.trash(item)
            log.record(item: item, contents: nil, trashed: trashed)
            return trashed
        }
        calls.mirrorJournalDirectory = snapshot.leftRoot.deletingLastPathComponent()
            .appendingPathComponent("MirrorJournalStore", isDirectory: true)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedDefaults(), fileOperationCalls: calls)
        model.startFileOperation(QueuedFileOperation(copyBatchPlan: try await mirrorPlan(snapshot)))
        try await waitUntil("mirror to finish") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        let row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertNotNil(row.mirrorQuarantine)

        model.undo(originTransferID: try XCTUnwrap(row.originTransferID))
        try await waitUntil("mirror undo") { !model.isMutationBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try read(right.appendingPathComponent("extra.txt")), "old")
        XCTAssertEqual(try mirrorQuarantines(beside: right), [], "Rollback removed the quarantine")
        XCTAssertNil(model.completedTransfers.first { $0.id == row.id }?.mirrorQuarantine,
                     "The row no longer names or offers the removed quarantine")
        XCTAssertTrue(log.entries.isEmpty, "Undo of the mirror uses no Trash")
    }

}

/// What a test's Trash call received and returned.
private final class TrashCallLog: @unchecked Sendable {
    struct Entry { let item: URL; let contents: String?; let trashed: URL? }
    private let lock = NSLock()
    private var recorded: [Entry] = []

    var entries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(item: URL, contents: String?, trashed: URL?) {
        lock.lock()
        recorded.append(Entry(item: item, contents: contents, trashed: trashed))
        lock.unlock()
    }
}
