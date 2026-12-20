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
    func testUndoMovePreflightsAllItemsBeforeRestoringAny() throws {
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let first = directory.appendingPathComponent("first.txt")
        let second = directory.appendingPathComponent("second.txt")
        let movedFirst = target.appendingPathComponent("first.txt")
        let movedSecond = target.appendingPathComponent("second.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("second".utf8))
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)

        try operations.move([first, second], to: target)
        try Data("changed".utf8).write(to: movedSecond)

        XCTAssertThrowsError(try history.undo())
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedFirst.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedSecond.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    func testTrashConfirmationCancelShowsVisibleCountAndSourceWithoutChangingData() async throws {
        let root = try temporaryDirectory()
        let visible = root.appendingPathComponent("visible.txt")
        let hidden = root.appendingPathComponent("hidden.txt")
        try Data("visible".utf8).write(to: visible)
        try Data("hidden".utf8).write(to: hidden)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.rightPanel.navigate(to: root)
        try await waitForPanel(model.rightPanel)
        model.activate(.right)
        model.rightPanel.selection = Set(model.rightPanel.entries.map(\.id))
        model.rightPanel.quickSearchQuery = "visible"
        model.requestTrash()
        let summary = try XCTUnwrap(model.localTrashConfirmationSummary)
        XCTAssertTrue(model.showTrashConfirmation)
        XCTAssertEqual(summary.itemCount, 1)
        XCTAssertEqual(summary.sourcePanel, .right)
        XCTAssertEqual(summary.sourceDirectory.standardizedFileURL, root.standardizedFileURL)
        XCTAssertEqual(summary.sampleNames, ["visible.txt"])
        XCTAssertFalse(summary.sampleNames.contains(".."))
        XCTAssertTrue(summary.message.contains(root.path))
        XCTAssertEqual(try Data(contentsOf: visible), Data("visible".utf8), "Request does not move anything")
        model.cancelTrashConfirmation()
        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertNil(model.localTrashConfirmationSummary)
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(try Data(contentsOf: visible), Data("visible".utf8))
        XCTAssertEqual(try Data(contentsOf: hidden), Data("hidden".utf8))
        model.rightPanel.setParentRowSelected(true)
        model.requestTrash()
        XCTAssertFalse(model.showTrashConfirmation, "The synthetic parent is not a trashable selection")
        XCTAssertNil(model.localTrashConfirmationSummary)
    }

    func testPermanentDeleteConfirmationCancelHasNoSideEffects() async throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("selected.txt")
        try Data("keep".utf8).write(to: target)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))

        model.requestPermanentDelete()
        try await waitForPermanentDeletePreparation(model)
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        XCTAssertEqual(model.permanentDeleteConfirmationSummary?.itemCount, 1)
        XCTAssertTrue(model.permanentDeleteConfirmationSummary?.message.contains(root.path) == true)
        model.cancelPermanentDeleteConfirmation()

        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        XCTAssertFalse(model.isMutationBusy)
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    @MainActor
    func testPermanentDeleteConfirmationRemovesOnlyConfirmedSelection() async throws {
        let root = try temporaryDirectory()
        let selected = root.appendingPathComponent("selected.txt")
        let neighbor = root.appendingPathComponent("neighbor.txt")
        try Data("remove me".utf8).write(to: selected)
        try Data("keep me".utf8).write(to: neighbor)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.activate(.left)
        model.leftPanel.selection = Set(model.leftPanel.entries.filter { $0.name == "selected.txt" }.map(\.id))

        model.requestPermanentDelete()
        try await waitForPermanentDeletePreparation(model)
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        XCTAssertEqual(model.permanentDeleteConfirmationSummary?.itemCount, 1)
        XCTAssertEqual(model.permanentDeleteConfirmationSummary?.sampleNames, ["selected.txt"])

        model.confirmPermanentDelete()
        try await waitForPermanentDeleteToFinish(model)

        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        XCTAssertEqual(try Data(contentsOf: neighbor), Data("keep me".utf8))
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.history.canUndo, "Permanent deletion must not claim app Undo history")
    }

    @MainActor
    func testPermanentDeletePreparationRunsOffMainActorAndCancellationIsInert() async throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("selected.txt")
        try Data("keep".utf8).write(to: target)
        let gate = SnapshotPreparationGate()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            permanentDeletionSnapshotPreparer: { root, sources, remoteRoot in
                gate.prepare()
                return try PermanentFileDeletion.captureSnapshot(root: root, sources: sources, remoteRoot: remoteRoot)
            }
        )
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))

        model.requestPermanentDelete()
        XCTAssertTrue(model.isPreparingPermanentDelete)
        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        let workerStarted = await gate.waitUntilStarted()
        XCTAssertTrue(workerStarted)

        let actorWasResponsive = await Task { @MainActor in
            XCTAssertTrue(model.isPreparingPermanentDelete)
            XCTAssertFalse(model.showPermanentDeleteConfirmation)
            model.cancelPermanentDeletePreparation()
            XCTAssertFalse(model.isPreparingPermanentDelete)
            XCTAssertFalse(model.showPermanentDeleteConfirmation)
            return true
        }.value
        XCTAssertTrue(actorWasResponsive)
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))

        gate.release()
        let workerFinished = await gate.waitUntilFinished()
        XCTAssertTrue(workerFinished)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        XCTAssertFalse(model.isMutationBusy)
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    @MainActor
    func testPermanentDeletePreparationRejectsNavigationAndChangedAfterSnapshot() async throws {
        let root = try temporaryDirectory()
        let otherRoot = try temporaryDirectory()
        let target = root.appendingPathComponent("selected.txt")
        try Data("other location".utf8).write(to: otherRoot.appendingPathComponent("other.txt"))
        try Data("original".utf8).write(to: target)
        let gate = SnapshotPreparationGate()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            permanentDeletionSnapshotPreparer: { root, sources, remoteRoot in
                gate.prepare()
                return try PermanentFileDeletion.captureSnapshot(root: root, sources: sources, remoteRoot: remoteRoot)
            }
        )
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))

        model.requestPermanentDelete()
        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        let workerStarted = await gate.waitUntilStarted()
        XCTAssertTrue(workerStarted)
        model.leftPanel.navigate(to: otherRoot)
        try await waitForPanel(model.leftPanel)
        gate.release()
        let workerFinished = await gate.waitUntilFinished()
        XCTAssertTrue(workerFinished)
        try await waitForPermanentDeletePreparationToFinish(model)
        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: target), Data("original".utf8))

        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))
        model.requestPermanentDelete()
        try await waitForPermanentDeletePreparation(model)
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        try FileManager.default.removeItem(at: target)
        try Data("replacement".utf8).write(to: target)

        model.confirmPermanentDelete()
        try await waitForPermanentDeleteToFinish(model)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: target), Data("replacement".utf8))
    }

    func testTrashConfirmMovesExactlyDisplayedVisibleItemsAndSupportsExistingUndo() async throws {
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("visible-one.txt")
        let second = root.appendingPathComponent("visible-two.txt")
        let hidden = root.appendingPathComponent("hidden.txt")
        for file in [first, second, hidden] { try Data(file.lastPathComponent.utf8).write(to: file) }
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationCalls: isolatedTrashCalls())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.activate(.left)
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))
        model.leftPanel.quickSearchQuery = "visible"
        model.requestTrash()
        XCTAssertEqual(model.localTrashConfirmationSummary?.itemCount, 2)
        defer { if model.history.canUndo { try? model.history.undo() } }
        model.confirmTrash()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertNil(model.localTrashConfirmationSummary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try Data(contentsOf: hidden), Data("hidden.txt".utf8))
        XCTAssertTrue(model.history.canUndo)
        try model.history.undo()
        XCTAssertEqual(try Data(contentsOf: first), Data("visible-one.txt".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("visible-two.txt".utf8))
    }

    func testTrashConfirmationRejectsSelectionChangedAfterItsSnapshot() async throws {
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        for file in [first, second] { try Data("keep".utf8).write(to: file) }
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationCalls: isolatedTrashCalls())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.activate(.left)
        model.leftPanel.selection = [first.path]
        model.requestTrash()
        model.leftPanel.selection = [second.path]
        model.confirmTrash()
        XCTAssertEqual(model.errorMessage, L10n.string("trash.confirm.changed"))
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(try Data(contentsOf: first), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("keep".utf8))
    }

    func testRemoteDeleteConfirmationIdentifiesSelectionAndEndpoint() throws {
        for scheme in [RemoteProtocol.ftp, .sftp] {
            let location = try RemoteLocation(scheme: scheme, host: "localhost", port: 1234)
            for count in [1, 2, 5, 7] {
                let sources = (0..<count).map { URL(fileURLWithPath: "/fixture/item\($0)") }
                let summary = TrashConfirmationSummary(sources: sources, panel: .left, directory: URL(fileURLWithPath: "/fixture"))
                let message = AppModel.remoteDeleteMessage(summary: summary, location: location)
                XCTAssertTrue(message.contains("\(scheme.rawValue.uppercased()) · localhost:1234"))
                XCTAssertTrue(message.contains("/fixture"))
                XCTAssertTrue(message.contains("item0"))
                XCTAssertEqual(summary.itemCount, count)
                XCTAssertEqual(summary.omittedCount, max(0, count - 5))
                if count > 5 { XCTAssertTrue(message.contains("2")); XCTAssertFalse(message.contains("item5")) }
            }
        }
    }

    func testDeleteConfirmationNamesTheItemsBeforePanelFolderAndPath() {
        let directory = URL(fileURLWithPath: "/fixture/Reports", isDirectory: true)
        let folderLine = L10n.string("trash.confirm.source", PanelID.right.title, "Reports") + "\n" + directory.path

        let single = TrashConfirmationSummary(sources: [directory.appendingPathComponent("plan.txt")], panel: .right, directory: directory)
        XCTAssertEqual(single.message, "plan.txt\n\n" + folderLine, "#245: one item starts with its name")
        XCTAssertEqual(single.permanentDeleteMessage, single.message)

        let names = (0..<7).map { "item\($0)" }
        let several = TrashConfirmationSummary(sources: names.map { directory.appendingPathComponent($0) }, panel: .right, directory: directory)
        let samples = names.prefix(TrashConfirmationSummary.maximumSampleCount).joined(separator: "\n")
        let omitted = L10n.string("trash.confirm.omitted", 2)
        XCTAssertEqual(several.message,
                       [L10n.string("trash.confirm.count", 7), samples, omitted, folderLine].joined(separator: "\n\n"))
        XCTAssertEqual(several.permanentDeleteMessage,
                       [L10n.string("delete.permanent.count", 7), samples, omitted, folderLine].joined(separator: "\n\n"))

        let root = TrashConfirmationSummary(sources: [URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")], panel: .left, directory: URL(fileURLWithPath: "/"))
        XCTAssertTrue(root.message.hasSuffix(L10n.string("trash.confirm.source", PanelID.left.title, "/") + "\n/"))

        XCTAssertEqual(L10n.string("trash.confirm.source", locale: Locale(identifier: "cs"), "Levý panel", "Reports"), "Levý panel · složka Reports")
        XCTAssertEqual(L10n.string("trash.confirm.source", locale: Locale(identifier: "en"), "Left Panel", "Reports"), "Left Panel · folder Reports")
    }

    func testTrashConfirmationDisplayIsBoundedForLargeSelectionsAndLongNames() {
        let sources = (0..<10_000).map { index in
            URL(fileURLWithPath: "/source/\(index)-" + String(repeating: "x", count: 200) + "\n.txt")
        }
        let summary = TrashConfirmationSummary(sources: sources, panel: .left, directory: URL(fileURLWithPath: "/source"))
        XCTAssertEqual(summary.itemCount, 10_000)
        XCTAssertEqual(summary.sampleNames.count, TrashConfirmationSummary.maximumSampleCount)
        XCTAssertEqual(summary.omittedCount, 9_995)
        XCTAssertTrue(summary.sampleNames.allSatisfy { $0.count <= TrashConfirmationSummary.maximumNameLength + 1 })
        XCTAssertTrue(summary.sampleNames.allSatisfy { !$0.contains("\n") })
        XCTAssertLessThan(summary.message.count, 1_000)
    }

    func testTrashConfirmationRejectsPanelSwitchedToFTP() async throws {
        let directory = try temporaryDirectory()
        let localFile = directory.appendingPathComponent("local.txt")
        try Data("keep".utf8).write(to: localFile)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationCalls: isolatedTrashCalls())
        let originalLeftDirectory = model.leftPanel.directory
        defer {
            model.detachRemote(from: .right)
            model.leftPanel.navigate(to: originalLeftDirectory)
        }
        model.leftPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        model.activePanel = .left
        model.leftPanel.selection = [try XCTUnwrap(model.leftPanel.entries.first { $0.url == localFile }?.id)]
        model.requestTrash()
        XCTAssertTrue(model.showTrashConfirmation)

        let location = try RemoteLocation(scheme: .ftps, host: "secure.example.test")
        let session = RemoteSession(location: location)
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location,
            session: session,
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 4, modified: nil)]
        )
        model.activePanel = .right
        model.rightPanel.selection = [try XCTUnwrap(model.rightPanel.entries.first?.id)]
        model.confirmTrash()

        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertEqual(model.errorMessage, L10n.string("error.remoteWriteDenied"))
        XCTAssertEqual(try Data(contentsOf: localFile), Data("keep".utf8))
    }
}
