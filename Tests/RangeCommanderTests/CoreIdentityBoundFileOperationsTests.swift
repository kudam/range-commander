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
    func testIdentityBoundCopyWorksThroughVarAliasAndReplaceStaging() async throws {
        let physicalRoot = try temporaryDirectory().resolvingSymlinksInPath()
        var aliasPath = physicalRoot.path
        if aliasPath.hasPrefix("/private/var/") {
            aliasPath = "/var/" + aliasPath.dropFirst("/private/var/".count)
        } else if aliasPath.hasPrefix("/private/tmp/") {
            aliasPath = "/tmp/" + aliasPath.dropFirst("/private/tmp/".count)
        }
        let root = try XCTUnwrap(URL(string: "file://" + aliasPath))
        XCTAssertTrue(root.path.hasPrefix("/var/"), "The planner fixture must present the original system alias")
        let sourceDirectory = root.appendingPathComponent("alias-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("alias-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("replace.txt")
        let destination = targetDirectory.appendingPathComponent("replace.txt")
        let sourceBytes = Data("replacement source".utf8)
        try sourceBytes.write(to: source)
        try Data("old target".utf8).write(to: destination)

        let sourceIdentity = try FileObjectIdentity.capture(at: source)
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory)
        let request = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [source],
            target: FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: targetDirectory,
                                          capability: .localFilesystem),
            targetDirectory: targetDirectory
        ))
        XCTAssertTrue(request.targetDirectory.path.hasPrefix("/private/var/"), "The /var alias is stored as its stable physical prefix")

        let conflicts = ConflictCounter()
        try await SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()).copyAsync(
            [source], to: targetDirectory,
            expectedSourceIdentities: [sourceIdentity], expectedTargetIdentity: targetIdentity,
            progress: { _ in },
            resolveConflict: { _, _ in await conflicts.choose(.replace) }
        )
        let replaceConflictCount = await conflicts.count
        XCTAssertEqual(replaceConflictCount, 1, "Replace must reach the resolver")
        XCTAssertEqual(try Data(contentsOf: destination), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)

        let specialName = "hash# query? literal%20.txt"
        let specialSource = sourceDirectory.appendingPathComponent(specialName)
        try Data("special path".utf8).write(to: specialSource)
        try await SafeFileOperations(history: OperationHistory()).copyAsync(
            [specialSource], to: targetDirectory,
            expectedSourceIdentities: [try FileObjectIdentity.capture(at: specialSource)],
            expectedTargetIdentity: targetIdentity,
            progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) }
        )
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent(specialName)), Data("special path".utf8))
        XCTAssertEqual(try Data(contentsOf: specialSource), Data("special path".utf8))
    }

    func testExternalFileDropRejectsChangedTargetAndCancelledConflictPreservesBothFiles() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("same.txt")
        let destination = targetDirectory.appendingPathComponent("same.txt")
        let sourceBytes = Data("Finder original".utf8)
        let destinationBytes = Data("existing target".utf8)
        try sourceBytes.write(to: source)
        try destinationBytes.write(to: destination)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.rightPanel.navigate(to: targetDirectory)
        try await waitForPanel(model.rightPanel)
        let request = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [source],
            target: FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id,
                                          directory: targetDirectory, capability: .localFilesystem),
            targetDirectory: targetDirectory
        ))

        let replacedTarget = root.appendingPathComponent("replaced-target", isDirectory: true)
        try FileManager.default.moveItem(at: targetDirectory, to: replacedTarget)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: false)
        let sentinel = targetDirectory.appendingPathComponent("sentinel.txt")
        try Data("replacement target".utf8).write(to: sentinel)
        XCTAssertFalse(model.submitExternalFileDrop(request), "A destination replaced after hover must be rejected")
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertNil(model.mutationState)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("replacement target".utf8))

        let capturedIdentity = try FileObjectIdentity.capture(at: replacedTarget)
        let conflicts = ConflictCounter()
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [source],
                to: replacedTarget,
                expectedSourceIdentities: request.sourceIdentities,
                expectedTargetIdentity: capturedIdentity,
                progress: { _ in },
                resolveConflict: { _, _ in await conflicts.choose(.cancel) }
            )
            XCTFail("Cancelling a copy conflict must keep both the Finder source and existing destination")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
            XCTAssertEqual(try Data(contentsOf: replacedTarget.appendingPathComponent("same.txt")), destinationBytes)
        } catch {
            XCTFail("Expected a clean wrapped cancellation, got \(String(reflecting: type(of: error)))")
        }
        let cancelConflictCount = await conflicts.count
        XCTAssertEqual(cancelConflictCount, 1, "Cancellation must be returned by the actual conflict resolver")
    }

    func testIdentityBoundCopyAndMoveRejectRetargetedAncestorBeforeMutation() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("parent", isDirectory: true)
        let target = parent.appendingPathComponent("target", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let decoyParent = root.appendingPathComponent("decoy-parent", isDirectory: true)
        let decoyTarget = decoyParent.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: decoyTarget, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("payload.txt")
        let sourceBytes = Data("source remains".utf8)
        let targetSentinel = target.appendingPathComponent("sentinel.txt")
        let decoySentinel = decoyTarget.appendingPathComponent("sentinel.txt")
        try sourceBytes.write(to: source)
        try Data("original target".utf8).write(to: targetSentinel)
        try Data("decoy target".utf8).write(to: decoySentinel)
        let sourceIdentity = try FileObjectIdentity.capture(at: source)
        let targetIdentity = try FileObjectIdentity.capture(at: target)

        let renamedParent = root.appendingPathComponent("original-parent", isDirectory: true)
        try FileManager.default.moveItem(at: parent, to: renamedParent)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: decoyParent)

        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [source], to: target,
                expectedSourceIdentities: [sourceIdentity], expectedTargetIdentity: targetIdentity,
                progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) }
            )
            XCTFail("A stale ancestor path must prevent copy")
        } catch let error as FileManagerError {
            guard case .itemChangedSinceOperation = error else { return XCTFail("Unexpected error: \(error)") }
        }
        do {
            _ = try await SafeFileOperations(history: OperationHistory()).moveAsync(
                [source], to: target,
                expectedSourceIdentities: [sourceIdentity], expectedTargetIdentity: targetIdentity,
                progress: { _ in }
            )
            XCTFail("A stale ancestor path must prevent move")
        } catch let error as FileManagerError {
            guard case .itemChangedSinceOperation = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: renamedParent.appendingPathComponent("target/sentinel.txt")), Data("original target".utf8))
        XCTAssertEqual(try Data(contentsOf: decoySentinel), Data("decoy target".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoyTarget.appendingPathComponent("payload.txt").path))
    }

    func testIdentityBoundOperationsRejectSymlinkToSameCapturedAncestor() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("same-parent", isDirectory: true)
        let target = parent.appendingPathComponent("target", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("same-source", isDirectory: true)
        let renamedParent = root.appendingPathComponent("same-parent-renamed", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("item.txt")
        try Data("keep".utf8).write(to: source)
        let targetIdentity = try FileObjectIdentity.capture(at: target)
        let sourceIdentity = try FileObjectIdentity.capture(at: source)
        try FileManager.default.moveItem(at: parent, to: renamedParent)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: renamedParent)

        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [source], to: target,
                expectedSourceIdentities: [sourceIdentity], expectedTargetIdentity: targetIdentity,
                progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) }
            )
            XCTFail("An ancestor symlink must be rejected even when it resolves to the captured directory")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(failure.message, FileManagerError.itemChangedSinceOperation(target).localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamedParent.appendingPathComponent("target/item.txt").path))
    }

    func testIdentityBoundCopyRollsBackPublishedItemWhenNextIterationFindsRetargetedPath() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("publish-parent", isDirectory: true)
        let target = parent.appendingPathComponent("target", isDirectory: true)
        let renamedParent = root.appendingPathComponent("publish-parent-renamed", isDirectory: true)
        let decoyParent = root.appendingPathComponent("publish-decoy", isDirectory: true)
        let decoyTarget = decoyParent.appendingPathComponent("target", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("publish-source", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: decoyTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let sources = [first, second]
        let sourceIdentities = try sources.map { try FileObjectIdentity.capture(at: $0) }
        let targetIdentity = try FileObjectIdentity.capture(at: target)
        let progressRecorder = ProgressRecorder()
        let history = OperationHistory()

        do {
            try await SafeFileOperations(history: history).copyAsync(
                sources, to: target,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { progress in
                    progressRecorder.append(progress)
                    guard progress.completed == 1, progress.completedBytes == 5 else { return }
                    let manager = FileManager.default
                    try? manager.moveItem(at: parent, to: renamedParent)
                    try? manager.createSymbolicLink(at: parent, withDestinationURL: decoyParent)
                }, resolveConflict: { _, _ in .init(choice: .cancel) }
            )
            XCTFail("The next source check must reject the retargeted ancestor")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(failure.message, FileManagerError.itemChangedSinceOperation(target).localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(progressRecorder.values.contains { $0.completed == 1 && $0.completedBytes != nil },
                      "The first item was published before the forced failure")
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamedParent.appendingPathComponent("target/first.txt").path),
                       "Rollback must follow the opened target directory after its parent moved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoyTarget.appendingPathComponent("first.txt").path))
    }

    func testIdentityBoundMoveRollbackUsesOpenedTargetAfterParentRename() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("move-parent", isDirectory: true)
        let target = parent.appendingPathComponent("target", isDirectory: true)
        let renamedParent = root.appendingPathComponent("move-parent-renamed", isDirectory: true)
        let decoyParent = root.appendingPathComponent("move-decoy", isDirectory: true)
        let decoyTarget = decoyParent.appendingPathComponent("target", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("move-source", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: decoyTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first move".utf8).write(to: first)
        try Data("second move".utf8).write(to: second)
        let sources = [first, second]
        let sourceIdentities = try sources.map { try FileObjectIdentity.capture(at: $0) }
        let targetIdentity = try FileObjectIdentity.capture(at: target)
        let progressRecorder = ProgressRecorder()

        do {
            _ = try await SafeFileOperations(history: OperationHistory()).moveAsync(
                sources, to: target,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { progress in
                    progressRecorder.append(progress)
                    guard progress.completed == 1 else { return }
                    let manager = FileManager.default
                    try? manager.moveItem(at: parent, to: renamedParent)
                    try? manager.createSymbolicLink(at: parent, withDestinationURL: decoyParent)
                }
            )
            XCTFail("The second item must reject the retargeted target path")
        } catch let error as FileManagerError {
            guard case .itemChangedSinceOperation = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(progressRecorder.values.map(\.completed), [1])
        XCTAssertEqual(try Data(contentsOf: first), Data("first move".utf8), "The first moved item must be restored to its source")
        XCTAssertEqual(try Data(contentsOf: second), Data("second move".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamedParent.appendingPathComponent("target/first.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoyTarget.appendingPathComponent("first.txt").path))
    }

    func testIdentityBoundMoveRollbackUsesOpenedParentsWithoutRename() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("move-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("move-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first move".utf8).write(to: first)
        try Data("second move".utf8).write(to: second)
        let sources = [first, second]
        let sourceIdentities = try sources.map { try FileObjectIdentity.capture(at: $0) }
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory)

        do {
            _ = try await SafeFileOperations(history: OperationHistory()).moveAsync(
                sources, to: targetDirectory,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { progress in
                    guard progress.completed == 1 else { return }
                    try? FileManager.default.removeItem(at: second)
                    try? Data("replacement second".utf8).write(to: second)
                }
            )
            XCTFail("The changed second source must fail and roll back the first move")
        } catch let error as FileManagerError {
            guard case .itemChangedSinceOperation = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(try Data(contentsOf: first), Data("first move".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("replacement second".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("first.txt").path))
    }

    func testIdentityBoundMoveRollbackRejectsDanglingSymlinkAtSourceLeaf() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("move-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("move-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first move".utf8).write(to: first)
        try Data("second move".utf8).write(to: second)
        let sources = [first, second]
        let sourceIdentities = try sources.map { try FileObjectIdentity.capture(at: $0) }
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory)

        do {
            _ = try await SafeFileOperations(history: OperationHistory()).moveAsync(
                sources, to: targetDirectory,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { progress in
                    guard progress.completed == 1 else { return }
                    try? FileManager.default.createSymbolicLink(atPath: first.path, withDestinationPath: "missing-target")
                    try? FileManager.default.removeItem(at: second)
                    try? Data("replacement second".utf8).write(to: second)
                }
            )
            XCTFail("The source leaf symlink must prevent rollback from overwriting it")
        } catch let error as FileManagerError {
            guard case .rollbackFailed = error else { return XCTFail("Unexpected error: \(error)") }
        }

        var sourceInfo = stat()
        XCTAssertEqual(first.path.withCString { lstat($0, &sourceInfo) }, 0)
        XCTAssertEqual(sourceInfo.st_mode & S_IFMT, mode_t(S_IFLNK))
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("first.txt")), Data("first move".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("replacement second".utf8))
    }

    func testIdentityBoundReplaceCancellationRestoresOriginsAlreadyMovedToTrash() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("replace-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("replace-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceA = sourceDirectory.appendingPathComponent("a.txt")
        let sourceB = sourceDirectory.appendingPathComponent("b.txt")
        let targetA = targetDirectory.appendingPathComponent("a.txt")
        let targetB = targetDirectory.appendingPathComponent("b.txt")
        try Data("new A".utf8).write(to: sourceA)
        try Data("new B".utf8).write(to: sourceB)
        try Data("original A".utf8).write(to: targetA)
        try Data("original B".utf8).write(to: targetB)
        let sourceIdentities = try [FileObjectIdentity.capture(at: sourceA), FileObjectIdentity.capture(at: sourceB)]
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory)
        let progressRecorder = ProgressRecorder()
        let conflicts = ConflictCounter()
        let calls = isolatedTrashCalls()

        let operation = Task {
            try await SafeFileOperations(history: OperationHistory(), calls: calls).copyAsync(
                [sourceA, sourceB], to: targetDirectory,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { progress in
                    progressRecorder.append(progress)
                    // This event is emitted after the first original has returned from the Trash call.
                    if progress.completed == 2, progress.completedBytes == nil {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                },
                resolveConflict: { _, _ in await conflicts.choose(.replace, all: true) }
            )
        }

        do {
            _ = try await operation.value
            XCTFail("Cancellation after the first Replace origin reaches Trash must roll back the batch")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(failure.message, CancellationError().localizedDescription)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(progressRecorder.values.contains { $0.completed == 2 && $0.completedBytes == nil },
                      "The callback proves the first origin was moved to Trash before cancellation")
        let conflictCount = await conflicts.count
        XCTAssertEqual(conflictCount, 1)
        XCTAssertEqual(try Data(contentsOf: targetA), Data("original A".utf8))
        XCTAssertEqual(try Data(contentsOf: targetB), Data("original B".utf8))
        XCTAssertEqual(try Data(contentsOf: sourceA), Data("new A".utf8))
        XCTAssertEqual(try Data(contentsOf: sourceB), Data("new B".utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: targetDirectory.path)
            .allSatisfy { !$0.hasPrefix(".range-commander-recovery-") }, "Rollback must remove staging directories")
    }

    func testIdentityBoundCopyRevalidatesAfterConflictAndRollsBackPriorItems() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parent = root.appendingPathComponent("parent", isDirectory: true)
        let target = parent.appendingPathComponent("target", isDirectory: true)
        let renamedParent = root.appendingPathComponent("original-parent", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let decoyParent = root.appendingPathComponent("decoy-parent", isDirectory: true)
        let decoyTarget = decoyParent.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: decoyTarget, withIntermediateDirectories: true)

        let first = sourceDirectory.appendingPathComponent("first.txt")
        let conflict = sourceDirectory.appendingPathComponent("conflict.txt")
        let originalConflict = target.appendingPathComponent("conflict.txt")
        let firstBytes = Data("first source".utf8)
        let conflictBytes = Data("source conflict".utf8)
        let originalConflictBytes = Data("original conflict".utf8)
        let decoyBytes = Data("decoy sentinel".utf8)
        try firstBytes.write(to: first)
        try conflictBytes.write(to: conflict)
        try originalConflictBytes.write(to: originalConflict)
        try decoyBytes.write(to: decoyTarget.appendingPathComponent("sentinel.txt"))

        let sourceIdentities = try [FileObjectIdentity.capture(at: first), FileObjectIdentity.capture(at: conflict)]
        let targetIdentity = try FileObjectIdentity.capture(at: target)
        let conflicts = ConflictCounter()
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [first, conflict], to: target,
                expectedSourceIdentities: sourceIdentities, expectedTargetIdentity: targetIdentity,
                progress: { _ in },
                resolveConflict: { _, _ in
                    _ = await conflicts.choose(.replace)
                    let manager = FileManager.default
                    try? manager.moveItem(at: parent, to: renamedParent)
                    try? manager.createSymbolicLink(at: parent, withDestinationURL: decoyParent)
                    return CopyConflictDecision(choice: .replace)
                }
            )
            XCTFail("Retargeting a parent during conflict resolution must reject the pending copy")
        } catch let error as LocalCopyExecutionFailure {
            XCTAssertEqual(error.disposition, .clean)
            XCTAssertFalse(error.wasCancellation)
        }
        let conflictCount = await conflicts.count
        XCTAssertEqual(conflictCount, 1, "The second item must reach its conflict resolver before the path is retargeted")

        let originalTargetAfterRetarget = renamedParent.appendingPathComponent("target", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parent.path))
        XCTAssertEqual(try Data(contentsOf: first), firstBytes)
        XCTAssertEqual(try Data(contentsOf: conflict), conflictBytes)
        XCTAssertEqual(try Data(contentsOf: originalTargetAfterRetarget.appendingPathComponent("conflict.txt")), originalConflictBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalTargetAfterRetarget.appendingPathComponent("first.txt").path),
                       "Previously copied items must be rolled back through the captured target directory")
        XCTAssertEqual(try Data(contentsOf: decoyTarget.appendingPathComponent("sentinel.txt")), decoyBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoyTarget.appendingPathComponent("first.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: decoyTarget.appendingPathComponent("conflict.txt").path))
    }

    func testInternalDropQueueSubmitsExplicitRequestAndSafeRunnerRechecksIdentities() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("payload.txt")
        try Data("payload".utf8).write(to: source)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: sourceDirectory)
        model.rightPanel.navigate(to: targetDirectory)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        let sourceObject = InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id,
                                                  directory: sourceDirectory, capability: .localFilesystem,
                                                  url: source, identity: try FileObjectIdentity.capture(at: source))
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id,
                                             directory: targetDirectory, capability: .localFilesystem)
        let request = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [sourceObject], target: endpoint, targetDirectory: targetDirectory,
            modifiers: FileDropModifiers(command: false, option: true), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertTrue(model.submitInternalFileDrop(request))
        try await waitForMutationToFinish(model)
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("payload.txt")), Data("payload".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "Copy leaves its source intact")

        let moveSource = sourceDirectory.appendingPathComponent("move-me.txt")
        try Data("move".utf8).write(to: moveSource)
        let moveObject = InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id,
                                                directory: sourceDirectory, capability: .localFilesystem,
                                                url: moveSource, identity: try FileObjectIdentity.capture(at: moveSource))
        let moveRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [moveObject], target: endpoint, targetDirectory: targetDirectory,
            modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(moveRequest.action, .move)
        XCTAssertTrue(model.submitInternalFileDrop(moveRequest))
        try await waitForMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moveSource.path))
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("move-me.txt")), Data("move".utf8))

        let conflictingSource = sourceDirectory.appendingPathComponent("conflict.txt")
        let conflictingDestination = targetDirectory.appendingPathComponent("conflict.txt")
        try Data("source".utf8).write(to: conflictingSource)
        try Data("destination".utf8).write(to: conflictingDestination)
        let conflictIdentity = try FileObjectIdentity.capture(at: conflictingSource)
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory)
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [conflictingSource], to: targetDirectory,
                expectedSourceIdentities: [conflictIdentity], expectedTargetIdentity: targetIdentity,
                progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) }
            )
            XCTFail("A cancelled conflict must not publish the source")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
            XCTAssertEqual(try Data(contentsOf: conflictingDestination), Data("destination".utf8))
            XCTAssertTrue(FileManager.default.fileExists(atPath: conflictingSource.path))
        } catch {
            XCTFail("Expected a clean wrapped cancellation, got \(String(reflecting: type(of: error)))")
        }

        let staleTarget = root.appendingPathComponent("stale-target", isDirectory: true)
        try FileManager.default.createDirectory(at: staleTarget, withIntermediateDirectories: false)
        let staleSource = sourceDirectory.appendingPathComponent("replace-me.txt")
        try Data("original".utf8).write(to: staleSource)
        let staleIdentity = try FileObjectIdentity.capture(at: staleSource)
        let replacement = sourceDirectory.appendingPathComponent("replacement")
        try Data("replacement".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: staleSource)
        try FileManager.default.moveItem(at: replacement, to: staleSource)
        let staleTargetIdentity = try FileObjectIdentity.capture(at: staleTarget)
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [staleSource], to: staleTarget,
                expectedSourceIdentities: [staleIdentity], expectedTargetIdentity: staleTargetIdentity,
                progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) }
            )
            XCTFail("Stale source identity must fail before copying a replacement")
        } catch let error as FileManagerError {
            guard case .copySourceChanged(let changedURL) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(changedURL, staleSource)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTarget.appendingPathComponent("replace-me.txt").path))
    }

    func testInternalDropRejectsSourceOrDestinationReplacementAfterPlanning() async throws {
        for replaceSource in [true, false] {
            let root = try temporaryDirectory()
            let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
            let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)

            let sourceURL = sourceDirectory.appendingPathComponent("payload.txt")
            let sourceBytes = Data("original source".utf8)
            let destinationBytes = Data("destination sentinel".utf8)
            try sourceBytes.write(to: sourceURL)
            try destinationBytes.write(to: targetDirectory.appendingPathComponent("preserved.txt"))

            let model = AppModel(userDefaults: isolatedSessionDefaults())
            model.leftPanel.navigate(to: sourceDirectory)
            model.rightPanel.navigate(to: targetDirectory)
            try await waitForPanel(model.leftPanel)
            try await waitForPanel(model.rightPanel)

            let source = InternalFileDropSource(
                panelID: .left,
                tabID: model.leftPanel.id,
                directory: sourceDirectory,
                capability: .localFilesystem,
                url: sourceURL,
                identity: try FileObjectIdentity.capture(at: sourceURL)
            )
            let target = FileTableDropEndpoint(
                panelID: .right,
                tabID: model.rightPanel.id,
                directory: targetDirectory,
                capability: .localFilesystem
            )
            let request = try XCTUnwrap(FileDropPlanner.makeRequest(
                sources: [source],
                target: target,
                targetDirectory: targetDirectory,
                modifiers: FileDropModifiers(),
                sourceOperationMask: [.copy, .move]
            ))

            if replaceSource {
                try FileManager.default.moveItem(
                    at: sourceURL,
                    to: sourceDirectory.appendingPathComponent("original-source.txt")
                )
                try Data("replacement source".utf8).write(to: sourceURL)
            } else {
                try FileManager.default.moveItem(
                    at: targetDirectory,
                    to: root.appendingPathComponent("original-target", isDirectory: true)
                )
                try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: false)
                try Data("replacement destination".utf8)
                    .write(to: targetDirectory.appendingPathComponent("replacement.txt"))
            }

            XCTAssertFalse(model.submitInternalFileDrop(request), "A stale source or target identity must be rejected")
            XCTAssertTrue(model.queuedFileOperations.isEmpty)
            XCTAssertNil(model.mutationState)
            XCTAssertFalse(model.isMutationBusy)

            let expectedSource = replaceSource ? Data("replacement source".utf8) : sourceBytes
            XCTAssertEqual(try Data(contentsOf: sourceURL), expectedSource)
            if replaceSource {
                XCTAssertEqual(
                    try Data(contentsOf: targetDirectory.appendingPathComponent("preserved.txt")),
                    destinationBytes
                )
                XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("payload.txt").path))
            } else {
                XCTAssertEqual(
                    try Data(contentsOf: targetDirectory.appendingPathComponent("replacement.txt")),
                    Data("replacement destination".utf8)
                )
                XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("payload.txt").path))
            }
        }
    }

    func testInternalMoveDropConflictPreservesSourceAndDestinationContents() async throws {
        failOnPrompt()
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)

        let sourceURL = sourceDirectory.appendingPathComponent("same-name.txt")
        let destinationURL = targetDirectory.appendingPathComponent("same-name.txt")
        let sourceBytes = Data("source bytes".utf8)
        let destinationBytes = Data("destination bytes".utf8)
        try sourceBytes.write(to: sourceURL)
        try destinationBytes.write(to: destinationURL)

        let identities = try [sourceURL, destinationURL].map { try FileObjectIdentity.capture(at: $0) }
        func assertUnchanged(_ description: String) throws {
            XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes, description)
            XCTAssertEqual(try Data(contentsOf: destinationURL), destinationBytes, description)
            XCTAssertEqual(try [sourceURL, destinationURL].map { try FileObjectIdentity.capture(at: $0) }, identities, description)
            for folder in [sourceDirectory, targetDirectory] {
                XCTAssertEqual(try listedNames(atPath: folder.path), ["same-name.txt"], description)
            }
        }
        let history = OperationHistory()
        let runner = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { item in
            XCTFail("Nothing may go to the Trash: \(item.path)")
            throw CocoaError(.featureUnsupported)
        }))

        // Without a resolver, a collision is still an error.
        do {
            try await runner.moveAsync([sourceURL], to: targetDirectory, expectedSourceIdentities: [identities[0]],
                                       expectedTargetIdentity: try FileObjectIdentity.capture(at: targetDirectory),
                                       progress: { _ in })
            XCTFail("A destination-name conflict should fail the move")
        } catch FileManagerError.destinationExists(let url) {
            XCTAssertEqual(physicalPath(url), physicalPath(destinationURL))
        }
        try assertUnchanged("without a resolver")
        XCTAssertFalse(history.canUndo)

        let questions = MoveQuestions([.cancel])
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner, copyConflictResolver: questions.resolver)
        model.leftPanel.navigate(to: sourceDirectory)
        model.rightPanel.navigate(to: targetDirectory)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)

        let source = InternalFileDropSource(
            panelID: .left,
            tabID: model.leftPanel.id,
            directory: sourceDirectory,
            capability: .localFilesystem,
            url: sourceURL,
            identity: try FileObjectIdentity.capture(at: sourceURL)
        )
        let target = FileTableDropEndpoint(
            panelID: .right,
            tabID: model.rightPanel.id,
            directory: targetDirectory,
            capability: .localFilesystem
        )
        let request = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [source],
            target: target,
            targetDirectory: targetDirectory,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(request.action, .move)
        XCTAssertTrue(model.submitInternalFileDrop(request))
        try await waitForMutationToFinish(model)

        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertNil(model.mutationState)
        XCTAssertEqual(questions.asked, [[physicalPath(sourceURL), physicalPath(destinationURL)]])
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.cancelled])
        XCTAssertEqual(model.completedTransfers.map(\.copyResults), [[]])
        XCTAssertNil(model.errorMessage, "A cancelled question is not an error")
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(model.history.canUndo)
        try assertUnchanged("cancelled")
    }

    func testRegularMoveRejectsChangedSourceOrTargetBetweenEnqueueAndExecution() async throws {
        for replaceSource in [true, false] {
            let root = try temporaryDirectory().resolvingSymlinksInPath()
            let left = root.appendingPathComponent("left", isDirectory: true)
            let right = root.appendingPathComponent("right", isDirectory: true)
            let blockerTarget = root.appendingPathComponent("blocker-target", isDirectory: true)
            try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: blockerTarget, withIntermediateDirectories: true)

            let blockerSource = left.appendingPathComponent("blocker.txt")
            let moveSource = left.appendingPathComponent("move-me.txt")
            try Data("blocker".utf8).write(to: blockerSource)
            try Data("original move source".utf8).write(to: moveSource)

            let history = OperationHistory()
            let runner = BlockingSafeFileOperationRunner(operations: SafeFileOperations(history: history))
            defer { runner.release(); runner.releaseAfterCompletion() }
            let model = AppModel(
                previewService: InertPreviewService(),
                userDefaults: isolatedSessionDefaults(),
                fileOperationRunner: runner
            )
            model.leftPanel.navigate(to: left)
            model.rightPanel.navigate(to: blockerTarget)
            try await waitForPanel(model.leftPanel)
            try await waitForPanel(model.rightPanel)
            model.leftPanel.selection = [try FileEntry(url: blockerSource).id]
            model.copySelection()
            try await waitForRunnerBlockedBounded(runner, model: model)

            model.rightPanel.navigate(to: right)
            try await waitForPanel(model.rightPanel)
            model.leftPanel.selection = [try FileEntry(url: moveSource).id]
            model.moveSelection()

            XCTAssertEqual(model.queuedFileOperations.count, 1)
            let queued = try XCTUnwrap(model.queuedFileOperations.first)
            XCTAssertEqual(queued.kind, .move)
            XCTAssertNotNil(queued.expectedSourceIdentities)
            XCTAssertNotNil(queued.expectedTargetIdentity)

            let displaced = root.appendingPathComponent("displaced-\(replaceSource ? "source" : "target")")
            if replaceSource {
                try FileManager.default.moveItem(at: moveSource, to: displaced)
                try Data("replacement move source".utf8).write(to: moveSource)
            } else {
                try FileManager.default.moveItem(at: right, to: displaced)
                try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
                try Data("replacement target sentinel".utf8)
                    .write(to: right.appendingPathComponent("sentinel.txt"))
            }

            runner.release()
            try await waitForMutationToFinish(model)

            XCTAssertNotNil(model.errorMessage, "Regular Move must fail when source or target changes after enqueue")
            XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("move-me.txt").path))
            if replaceSource {
                XCTAssertEqual(try Data(contentsOf: moveSource), Data("replacement move source".utf8))
                XCTAssertEqual(try Data(contentsOf: displaced), Data("original move source".utf8))
            } else {
                XCTAssertEqual(try Data(contentsOf: moveSource), Data("original move source".utf8))
                XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("sentinel.txt")),
                               Data("replacement target sentinel".utf8))
                XCTAssertFalse(FileManager.default.fileExists(atPath: displaced.appendingPathComponent("move-me.txt").path))
            }
        }
    }
}
