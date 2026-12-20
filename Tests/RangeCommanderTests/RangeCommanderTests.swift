import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

// Shared fixtures for the thematic RangeCommanderTests extensions.
@MainActor
final class RangeCommanderTests: XCTestCase {
    func physicalFilePath(_ url: URL) -> String {
        let path = FileDropPlanner.physicalSystemAliasURL(url).path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func isolatedSessionDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        // These regression fixtures exercise the existing immediate transfer mode.
        // TransferConfirmationTests cover the default-on confirmation separately.
        defaults.set(false, forKey: "confirmCopyAndMove")
        return defaults
    }

    func waitForPanel(_ panel: PanelModel) async throws {
        try await waitUntil("panel load at \(panel.directory.path)") { !panel.isLoading }
    }

    @MainActor
    func waitForPermanentDeletePreparation(_ model: AppModel) async throws {
        for _ in 0..<500 {
            if model.showPermanentDeleteConfirmation || !model.isPreparingPermanentDelete { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Permanent deletion snapshot preparation timed out")
    }

    @MainActor
    func waitForPermanentDeletePreparationToFinish(_ model: AppModel) async throws {
        for _ in 0..<500 {
            if !model.isPreparingPermanentDelete { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Permanent deletion snapshot preparation did not finish")
    }

    @MainActor
    func waitForPermanentDeleteToFinish(_ model: AppModel) async throws {
        for _ in 0..<500 {
            if !model.isMutationBusy { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Permanent deletion worker did not finish")
    }

    func waitForMutationToFinish(_ model: AppModel) async throws {
        try await waitUntil("file mutation to finish") { !model.isMutationBusy }
    }

    func waitForRetryMutationToFinish(_ model: AppModel) async throws {
        for _ in 0..<500 {
            if model.mutationState == nil { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Retry test mutation timed out; queued: \(model.queuedFileOperations.count), paused: \(model.isFileOperationQueuePaused)")
    }

    func waitForMutationStateToClear(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if model.mutationState == nil { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The active file operation did not finish; queue paused: \(model.isFileOperationQueuePaused), pending: \(model.queuedFileOperations.count)")
    }

    func retryableCopyFixture(
        archiveService: any ArchiveService = SystemArchiveService()
    ) async throws -> (AppModel, ControlledFileOperationRunner, CompletedTransfer, URL, URL, URL, URL) {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("retry.txt")
        let blocker = left.appendingPathComponent("blocker.txt")
        try Data("retry".utf8).write(to: source)
        try Data("blocker".utf8).write(to: blocker)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: isolatedSessionDefaults(), fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationStateToClear(model)

        let original = try XCTUnwrap(model.completedTransfers.first)
        XCTAssertEqual(original.failureDisposition, .clean)
        XCTAssertNotNil(original.retryIntent)
        model.errorMessage = nil
        return (model, runner, original, source, blocker, root, right)
    }

    func waitUntilStarted(_ service: BlockingArchiveService) async throws {
        for _ in 0..<100 {
            if service.hasStarted { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Archive operation did not start")
    }

    func queuedOperationFixture() async throws -> (
        AppModel, ControlledFileOperationRunner, URL, URL, URL, URL
    ) {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let first = left.appendingPathComponent("first.txt")
        let second = left.appendingPathComponent("second.txt")
        let third = left.appendingPathComponent("third.txt")
        for source in [first, second, third] {
            FileManager.default.createFile(atPath: source.path, contents: Data(source.lastPathComponent.utf8))
        }
        let runner = ControlledFileOperationRunner()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner,
            fileOperationCalls: isolatedTrashCalls()
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        model.leftPanel.selection = [try FileEntry(url: second).id]
        model.copySelection()
        model.leftPanel.selection = [try FileEntry(url: third).id]
        model.moveSelection()
        return (model, runner, first, second, third, right)
    }

    func waitForInvocationCount(_ count: Int, runner: ControlledFileOperationRunner) async throws {
        for _ in 0..<100 {
            if runner.invocations.count >= count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected at least \(count) file operation invocations")
    }

    func waitForBatchInvocation(_ count: Int, runner: ControlledFileOperationRunner) async throws {
        for _ in 0..<100 {
            if runner.batchPlans.count >= count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected at least \(count) batch operation invocations")
    }

    func waitForQueuePause(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if model.isFileOperationQueuePaused { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected the file operation queue to pause")
    }

    func waitForFTPMutationToClear(_ model: AppModel) async throws {
        for _ in 0..<100 {
            if !model.isFTPMutationBusy { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("FTP mutation did not finish")
    }

    func waitUntilRunnerBlocked(_ runner: BlockingSafeFileOperationRunner) async throws {
        for _ in 0..<100 {
            if runner.isBlocked { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected the safe file operation runner to block")
    }

    func waitForRunnerBlockedBounded(
        _ runner: BlockingSafeFileOperationRunner,
        model: AppModel? = nil
    ) async throws {
        for _ in 0..<100 {
            if runner.isBlocked { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let diagnostics = model.map { testDiagnostics($0, runner: runner) } ?? runner.gateDiagnostics
        throw testWaitTimeout("Runner did not block. \(diagnostics)")
    }

    func waitForDeterminateCopyProgress(
        _ model: AppModel,
        runner: BlockingSafeFileOperationRunner
    ) async throws -> MutationProgress {
        for _ in 0..<500 {
            if let progress = model.mutationState?.progress, progress.totalBytes != nil {
                return progress
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw testWaitTimeout("Copy byte totals were not published. \(testDiagnostics(model, runner: runner))")
    }

    func waitForRunnerCompletionBlockedBounded(
        _ runner: BlockingSafeFileOperationRunner,
        model: AppModel
    ) async throws {
        for _ in 0..<500 {
            if runner.isBlockedAfterCompletion { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw testWaitTimeout("Runner did not reach its completion gate. \(testDiagnostics(model, runner: runner))")
    }

    func waitForMutationToFinishBounded(
        _ model: AppModel,
        runner: BlockingSafeFileOperationRunner
    ) async throws {
        for _ in 0..<500 {
            if !model.isMutationBusy { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw testWaitTimeout("Mutation did not finish. \(testDiagnostics(model, runner: runner))")
    }

    func testDiagnostics(_ model: AppModel, runner: BlockingSafeFileOperationRunner) -> String {
        "mutationState=\(String(describing: model.mutationState)), queued=\(model.queuedFileOperations.count), " +
        "queuePaused=\(model.isFileOperationQueuePaused), runner=\(runner.gateDiagnostics)"
    }

    func testWaitTimeout(_ message: String) -> NSError {
        NSError(domain: "RangeCommanderTests.WaitTimeout", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
