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
    func testTransferHistoryShowsLocalizedRollbackCancellationAndKeepsRollbackFailureAsError() throws {
        let cancellation = CancellationError()
        let cancelledOutcome = CompletedTransferOutcome.resolve(error: cancellation, isCancelling: true)
        let cancelledTransfer = CompletedTransfer(
            id: UUID(), title: L10n.string("mutation.copy"),
            detail: cancelledOutcome.detail(error: cancellation, paths: ""),
            outcome: cancelledOutcome, completedAt: Date()
        )

        XCTAssertEqual(cancelledTransfer.outcome, .cancelled)
        XCTAssertEqual(cancelledTransfer.detail, L10n.string("transfers.cancelledRolledBack"))
        XCTAssertFalse(cancelledTransfer.detail.contains("CancellationError"))
        XCTAssertEqual(cancelledTransfer.iconName, "xmark.circle")
        XCTAssertFalse(cancelledTransfer.succeeded)

        let rollbackError = FolderCopyError.rollbackFailed(try temporaryDirectory().appendingPathComponent("recovery-file"))
        let failedOutcome = CompletedTransferOutcome.resolve(error: rollbackError, isCancelling: true)
        let failedTransfer = CompletedTransfer(
            id: UUID(), title: L10n.string("mutation.copy"),
            detail: failedOutcome.detail(error: rollbackError, paths: ""),
            outcome: failedOutcome, completedAt: Date()
        )

        XCTAssertEqual(failedTransfer.outcome, .failed)
        XCTAssertEqual(failedTransfer.detail, rollbackError.localizedDescription)
        XCTAssertEqual(failedTransfer.iconName, "exclamationmark.circle")
    }

    func testTransferHistoryUndoMatchesCurrentOperationAndRestoresFiles() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: source)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.submitCopyAsPlan(try CopyAsPlan(sources: [source], targetDirectory: target))
        try await waitForRetryMutationToFinish(model)
        let row = try XCTUnwrap(model.completedTransfers.last)
        let destination = target.appendingPathComponent("source.txt")
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
        XCTAssertTrue(row.canUndo(in: model.history))
        XCTAssertTrue(row.detail.contains(source.path))
        XCTAssertFalse(try XCTUnwrap(row.compactDetail).contains(source.path))

        model.history.record("unrelated") {}
        XCTAssertTrue(row.canUndo(in: model.history))
        try model.history.undo()

        model.history.record("conflicting", paths: [destination]) {}
        XCTAssertFalse(row.canUndo(in: model.history))
        try model.history.undo()
        XCTAssertTrue(row.canUndo(in: model.history))
        let remote = CompletedTransfer(id: UUID(), title: "remote", detail: "remote", outcome: .completed, completedAt: Date())
        XCTAssertFalse(remote.canUndo(in: model.history))
        model.undo()
        try await waitForRetryMutationToFinish(model)
        XCTAssertFalse(row.canUndo(in: model.history))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("original".utf8))
    }

    func testCopyUndoRemainsVisibleAndUndoesCopyAfterUnrelatedMinorAction() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        let unrelatedDir = root.appendingPathComponent("unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: false)
        try Data("copied payload".utf8).write(to: source)

        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.submitCopyAsPlan(try CopyAsPlan(sources: [source], targetDirectory: target))
        try await waitForRetryMutationToFinish(model)

        let row = try XCTUnwrap(model.completedTransfers.last)
        let originID = try XCTUnwrap(row.originTransferID)
        let destination = target.appendingPathComponent("source.txt")
        XCTAssertTrue(row.canUndo(in: model.history))

        // Perform an unrelated minor action (create directory elsewhere).
        try model.operations.createDirectory(named: "minor-folder", in: unrelatedDir)
        let createdFolder = unrelatedDir.appendingPathComponent("minor-folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdFolder.path))
        XCTAssertTrue(row.canUndo(in: model.history), "Copy Undo must stay visible after an unrelated minor action")

        // Invoking Copy Undo targets the copy specifically without undoing the unrelated folder.
        model.undo(originTransferID: originID)
        try await waitForRetryMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("copied payload".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdFolder.path))
        XCTAssertFalse(row.canUndo(in: model.history))
        XCTAssertTrue(model.history.canUndo)

        // The unrelated minor action remains on top of history and can still be undone.
        try model.history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: createdFolder.path))
        XCTAssertFalse(model.history.canUndo)
    }

    func testCopyTransferHistoryReportsCommittedConflictChoicesAndFinalNames() async throws {
        for choice in [CopyConflictChoice.skip, .keepBoth, .replace] {
            let root = try temporaryDirectory()
            let source = root.appendingPathComponent("report.txt")
            let target = root.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let destination = target.appendingPathComponent("report.txt")
            let occupied = target.appendingPathComponent("report (2).txt")
            try Data("new source".utf8).write(to: source)
            try Data("old destination".utf8).write(to: destination)
            try Data("occupied".utf8).write(to: occupied)
            let history = OperationHistory()
            let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                                 fileOperationRunner: SafeFileOperations(history: history, calls: isolatedTrashCalls()),
                                 copyConflictResolver: { _, _ in CopyConflictDecision(choice: choice) })
            let started = Date()
            model.submitCopyAsPlan(try CopyAsPlan(sources: [source], targetDirectory: target))
            try await waitForRetryMutationToFinish(model)
            let row = try XCTUnwrap(model.completedTransfers.last)
            let result = try XCTUnwrap(row.copyResults.first)
            XCTAssertEqual(row.outcome, .completed)
            XCTAssertEqual(row.copyResults.count, 1)
            XCTAssertGreaterThanOrEqual(row.completedAt, started)
            XCTAssertLessThanOrEqual(row.completedAt, Date())
            let expected: CopyItemResult.Outcome = choice == .skip ? .skipped : (choice == .replace ? .replaced : .keptBoth)
            XCTAssertEqual(result.outcome, expected)
            XCTAssertEqual(row.canUndo(in: history), choice != .skip)
            let output = choice == .keepBoth ? target.appendingPathComponent("report (3).txt") : destination
            XCTAssertEqual(result.destination, FileDropPlanner.physicalSystemAliasURL(output))
            XCTAssertTrue(row.detail.hasPrefix(expected.title + ": " + output.lastPathComponent))
            XCTAssertEqual(row.copySummary, L10n.string("transfers.copySummary", choice == .keepBoth ? 1 : 0,
                                                       choice == .skip ? 1 : 0, choice == .replace ? 1 : 0))
            XCTAssertEqual(try Data(contentsOf: destination), Data((choice == .replace ? "new source" : "old destination").utf8))
            if choice == .keepBoth { XCTAssertEqual(try Data(contentsOf: output), Data("new source".utf8)) }
            XCTAssertEqual(try Data(contentsOf: occupied), Data("occupied".utf8))
            model.removeCompletedTransfer(row.id)
            XCTAssertTrue(model.completedTransfers.isEmpty)
            XCTAssertEqual(try Data(contentsOf: output), Data((choice == .skip ? "old destination" : "new source").utf8))
            if choice == .skip { XCTAssertFalse(history.canUndo) }
            else {
                try history.undo()
                XCTAssertEqual(try Data(contentsOf: destination), Data("old destination".utf8))
                if choice == .keepBoth { XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)) }
            }
        }
    }

    func testCopyTransferHistoryMixedBatchCountsActualResultsAndRemovalKeepsFiles() async throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let names = ["new.txt", "skip.txt", "replace.txt", "both.txt"]
        let sources = names.map { root.appendingPathComponent($0) }
        for source in sources {
            try Data("new".utf8).write(to: source)
            if source.lastPathComponent != "new.txt" {
                try Data("old".utf8).write(to: target.appendingPathComponent(source.lastPathComponent))
            }
        }
        let history = OperationHistory()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: SafeFileOperations(history: history, calls: isolatedTrashCalls()),
                             copyConflictResolver: { source, _ in
                                 CopyConflictDecision(choice: source.lastPathComponent == "skip.txt" ? .skip
                                     : (source.lastPathComponent == "replace.txt" ? .replace : .keepBoth))
                             })
        model.submitCopyAsPlan(try CopyAsPlan(sources: sources, targetDirectory: target))
        try await waitForRetryMutationToFinish(model)
        let row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(row.copyResults.map(\.outcome), [.copied, .skipped, .replaced, .keptBoth])
        XCTAssertEqual(row.copySummary, L10n.string("transfers.copySummary", 2, 1, 1))
        XCTAssertTrue(row.detail.contains("both (2).txt"))
        model.removeCompletedTransfer(row.id)
        XCTAssertTrue(model.completedTransfers.isEmpty)
        for name in ["new.txt", "replace.txt", "both (2).txt"] {
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(name)), Data("new".utf8))
        }
        for name in ["skip.txt", "both.txt"] {
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(name)), Data("old".utf8))
        }
        try history.undo()
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("replace.txt")), Data("old".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: target.path)), Set(names.dropFirst()))
    }

    func testCopyTransferHistoryCancellationAndFailureDiscardRolledBackResults() async throws {
        for cancel in [true, false] {
            let root = try temporaryDirectory()
            let target = root.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let names = ["new.txt", "both.txt", "replace.txt", "stop.txt"]
            let sources = names.map { root.appendingPathComponent($0) }
            for source in sources {
                try Data("new".utf8).write(to: source)
                if source.lastPathComponent != "new.txt" {
                    try Data("old".utf8).write(to: target.appendingPathComponent(source.lastPathComponent))
                }
            }
            let history = OperationHistory()
            let runner = SafeFileOperations(history: history, copyFault: { point, _, destination in
                if !cancel, point == "stagingPrepared", destination.lastPathComponent == "stop.txt" {
                    throw CocoaError(.fileWriteNoPermission)
                }
            })
            let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                                 fileOperationRunner: runner, copyConflictResolver: { source, _ in
                                     CopyConflictDecision(choice: source.lastPathComponent == "both.txt" ? .keepBoth
                                         : (source.lastPathComponent == "stop.txt" && cancel ? .cancel : .replace))
                                 })
            model.submitCopyAsPlan(try CopyAsPlan(sources: sources, targetDirectory: target))
            try await waitForRetryMutationToFinish(model)
            let row = try XCTUnwrap(model.completedTransfers.last)
            XCTAssertEqual(row.outcome, cancel ? .cancelled : .failed)
            XCTAssertTrue(row.copyResults.isEmpty)
            XCTAssertNil(row.copySummary)
            XCTAssertFalse(row.succeeded)
            // #243: the row shows the same short summary as a completed copy; the full paths stay in the detail.
            let fullPaths = sources.map(\.path).joined(separator: ", ") + " → " + target.path
            let shortPaths = names.joined(separator: ", ") + " → target"
            XCTAssertTrue(row.detail.hasSuffix(" — " + fullPaths), row.detail)
            let compact = try XCTUnwrap(row.compactDetail)
            XCTAssertEqual(compact, String(row.detail.dropLast(fullPaths.count)) + shortPaths)
            if cancel {
                XCTAssertEqual(compact, L10n.string("transfers.cancelledRolledBack") + " — " + shortPaths)
                XCTAssertFalse(compact.contains(root.path), compact)
            }
            XCTAssertFalse(history.canUndo)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: target.path)), Set(names.dropFirst()))
            for name in names.dropFirst() {
                XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(name)), Data("old".utf8))
            }
        }
    }

    func testSafeCopyCancellationAfterPublicationReportsCleanRollback() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        try Data("copy me".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let relay = TaskCancellationRelay()
        let task = Task {
            _ = try await operations.copyAsync([source], to: target, progress: { value in
                if value.completed == 1 { relay.cancel() }
            })
        }
        relay.install(task)

        do {
            try await task.value
            XCTFail("Expected cancellation after publication")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(history.canUndo)
    }

    func testAsyncCopyChangedStagingIsReportedAsUncertainAndPreserved() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        let displaced = root.appendingPathComponent("displaced-stage")
        try Data("copy me".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let destination = target.appendingPathComponent("source.txt")
        try Data("original destination".utf8).write(to: destination)
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, copyFault: { point, staging, _ in
            guard point == "stagingPrepared" else { return }
            try FileManager.default.moveItem(at: staging, to: displaced)
            try Data("replacement stage".utf8).write(to: staging)
            throw CocoaError(.fileReadNoPermission)
        })

        do {
            try await operations.copyAsync([source], to: target, progress: { _ in }, resolveConflict: { _, _ in
                CopyConflictDecision(choice: .replace)
            })
            XCTFail("Expected changed staging to be reported")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertEqual(failure.disposition, .partialUncertain)
            XCTAssertTrue(failure.affectedPaths.contains { $0.lastPathComponent == "source.txt" && $0.deletingLastPathComponent().lastPathComponent.hasPrefix(".range-commander-recovery-") })
        }
        XCTAssertEqual(try Data(contentsOf: displaced), Data("copy me".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("original destination".utf8))
        let stageRoots = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".range-commander-recovery-") }
        XCTAssertEqual(stageRoots.count, 1)
        XCTAssertEqual(try Data(contentsOf: stageRoots[0].appendingPathComponent("source.txt")), Data("replacement stage".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testReplaceCopyAsExchangeRecoveryReportsExactPathsAndIsNotRetryable() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source-original.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        let recoveredOriginal = root.appendingPathComponent("recovered-original.txt")
        try Data("new copy".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let destination = target.appendingPathComponent("published-as.txt")
        try Data("original".utf8).write(to: destination)
        let stagingPath = CopyFaultURLRecorder()
        let runner = SafeFileOperations(history: OperationHistory(), copyFault: { point, staging, _ in
            guard point == "exchangePublished" else { return }
            stagingPath.record(staging)
            try FileManager.default.moveItem(at: staging, to: recoveredOriginal)
        })
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner,
                             copyConflictResolver: { _, _ in CopyConflictDecision(choice: .replace) })
        let plan = try CopyAsPlan(sources: [source], targetDirectory: target,
                                  destinationName: "published-as.txt")
        model.submitCopyAsPlan(plan)
        try await waitForMutationToFinish(model)

        let transfer = try XCTUnwrap(model.completedTransfers.last)
        let staging = try XCTUnwrap(stagingPath.value)
        XCTAssertEqual(transfer.failureDisposition, .rollbackFailed)
        XCTAssertNil(transfer.retryIntent)
        XCTAssertFalse(model.canRetryTransfer(transfer))
        XCTAssertTrue(transfer.detail.contains(destination.path), "Evidence must name the Copy As publication path")
        XCTAssertTrue(transfer.detail.contains(staging.path), "Evidence must name the unverified staged path")
        XCTAssertEqual(try Data(contentsOf: destination), Data("new copy".utf8))
        XCTAssertEqual(try Data(contentsOf: recoveredOriginal), Data("original".utf8))
    }

    func testCopyAsCleanFailureCanBeRetriedToExactDestinationName() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("original-name.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        try Data("source contents".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let destination = target.appendingPathComponent("edited-name.md")
        try Data("original destination".utf8).write(to: destination)
        let failOnce = CopyFaultOneShot()
        let history = OperationHistory()
        let runner = SafeFileOperations(history: history, copyFault: { point, _, _ in
            guard point == "stagingPrepared", failOnce.claim() else { return }
            throw CocoaError(.fileReadNoPermission)
        }, calls: isolatedTrashCalls())
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner,
                             copyConflictResolver: { _, _ in CopyConflictDecision(choice: .replace) })
        let plan = try CopyAsPlan(sources: [source], targetDirectory: target,
                                  destinationName: "edited-name.md")

        model.submitCopyAsPlan(plan)
        try await waitForRetryMutationToFinish(model)
        let original = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(original.failureDisposition, .clean)
        XCTAssertEqual(try XCTUnwrap(original.retryIntent).destinationURL, destination.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: destination), Data("original destination".utf8))
        model.errorMessage = nil
        XCTAssertTrue(model.canRetryTransfer(original))

        model.retryFailedTransfer(original.id)
        try await waitForRetryMutationToFinish(model)

        let retry = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(retry.retryParentTransferID, original.id)
        XCTAssertEqual(retry.outcome, .completed)
        XCTAssertEqual(try Data(contentsOf: destination), Data("source contents".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("source contents".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(source.lastPathComponent).path))
        XCTAssertTrue(history.canUndo)
    }

    func testRetryRevalidatesSourceAfterConflictPromptWithoutWriting() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("original-name.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        try Data("initial source".utf8).write(to: source)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let destination = target.appendingPathComponent("renamed-destination.txt")
        try Data("destination occupant".utf8).write(to: destination)
        let failOnce = CopyFaultOneShot()
        let promptCount = CopyConflictPromptCounter()
        let history = OperationHistory()
        let runner = SafeFileOperations(history: history, copyFault: { point, _, _ in
            guard point == "stagingPrepared", failOnce.claim() else { return }
            throw CocoaError(.fileReadNoPermission)
        })
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner,
                             copyConflictResolver: { _, _ in
                                 if promptCount.increment() == 2 {
                                     try? Data("changed during prompt".utf8).write(to: source)
                                 }
                                 return CopyConflictDecision(choice: .replace)
                             })
        model.submitCopyAsPlan(try CopyAsPlan(sources: [source], targetDirectory: target,
                                              destinationName: "renamed-destination.txt"))
        try await waitForRetryMutationToFinish(model)
        let original = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(original.failureDisposition, .clean)
        model.errorMessage = nil

        model.retryFailedTransfer(original.id)
        try await waitForRetryMutationToFinish(model)

        XCTAssertEqual(try Data(contentsOf: source), Data("changed during prompt".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("destination occupant".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [destination.lastPathComponent])
        XCTAssertEqual(model.completedTransfers.first?.id, original.id)
        XCTAssertEqual(model.completedTransfers.first?.outcome, .failed)
        let retry = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(retry.outcome, .failed)
        XCTAssertNil(retry.retryIntent)
        XCTAssertTrue(retry.detail.contains(source.lastPathComponent))
        XCTAssertFalse(history.canUndo)
    }
}
