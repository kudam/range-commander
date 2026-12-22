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
    func testBatchRenameLiteralAffixesAndUndo() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("one.txt")
        let second = directory.appendingPathComponent("two.jpg")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        let plan = try service.previewAffixes(sources: [first, second], prefix: "$1\\.", suffix: "_$2")
        XCTAssertEqual(plan.map { $0.candidate.lastPathComponent }, ["$1\\.one_$2.txt", "$1\\.two_$2.jpg"])
        XCTAssertTrue(plan.allSatisfy(\.isExecutable))
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        try service.apply(plan)
        XCTAssertEqual(try Data(contentsOf: plan[0].candidate), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: plan[1].candidate), Data("two".utf8))
        try history.undo()
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two".utf8))
        try Data().write(to: plan[0].candidate)
        XCTAssertEqual(try service.previewAffixes(sources: [first, second], prefix: "$1\\.", suffix: "_$2")[0].status, .conflict)
    }

    func testBatchRenamePreviewUsesRegexAndDetectsNoConflict() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("IMG_001.jpg")
        let second = directory.appendingPathComponent("IMG_002.jpg")
        FileManager.default.createFile(atPath: first.path, contents: Data())
        FileManager.default.createFile(atPath: second.path, contents: Data())

        let service = BatchRenameService(history: OperationHistory())
        let plan = try service.preview(
            sources: [first, second],
            pattern: "^IMG_(.*?)(\\.[^.]+)$",
            replacement: "photo_$1$2"
        )

        XCTAssertEqual(plan.map { $0.candidate.lastPathComponent }, ["photo_001.jpg", "photo_002.jpg"])
        XCTAssertTrue(plan.allSatisfy(\.isExecutable))
    }

    func testBatchRenamePreviewPreservesLongAndShortNamesForComparison() throws {
        let directory = try temporaryDirectory()
        let longOriginalName = "\(String(repeating: "a", count: 120))-SOURCE-distinct-tail-123456.txt"
        let longCandidateName = "\(String(repeating: "a", count: 120))-RENAMED-distinct-tail-123456.txt"
        let shortOriginalName = "short-SOURCE.txt"
        let shortCandidateName = "short-RENAMED.txt"
        let longSource = directory.appendingPathComponent(longOriginalName)
        let shortSource = directory.appendingPathComponent(shortOriginalName)
        FileManager.default.createFile(atPath: longSource.path, contents: Data())
        FileManager.default.createFile(atPath: shortSource.path, contents: Data())

        let plan = try BatchRenameService(history: OperationHistory()).preview(
            sources: [longSource, shortSource],
            pattern: "^(.*)-SOURCE(.*)$",
            replacement: "$1-RENAMED$2"
        )

        XCTAssertEqual(plan.map { $0.original.lastPathComponent }, [longOriginalName, shortOriginalName])
        XCTAssertEqual(plan.map { $0.candidate.lastPathComponent }, [longCandidateName, shortCandidateName])
    }

    func testSingleRenameUsesLiteralFilenameAndLeavesExtensionChoiceExplicit() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("report.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("content".utf8))
        let history = OperationHistory()
        let service = BatchRenameService(history: history)

        let plan = service.previewSingle(source: source, newName: "report final.md")
        XCTAssertEqual(plan.status, .ready)
        XCTAssertEqual(plan.candidate.lastPathComponent, "report final.md")

        try service.apply([plan])
        let renamed = directory.appendingPathComponent("report final.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertEqual(try Data(contentsOf: renamed), Data("content".utf8))

        try history.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
    }

    func testSingleRenamePreviewRejectsInvalidNamesAndExistingDestinations() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.txt")
        let occupied = directory.appendingPathComponent("occupied.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        FileManager.default.createFile(atPath: occupied.path, contents: Data())
        let service = BatchRenameService(history: OperationHistory())

        XCTAssertEqual(service.previewSingle(source: source, newName: "occupied.txt").status, .conflict)
        XCTAssertEqual(service.previewSingle(source: source, newName: "nested/name.txt").status, .invalid)
        XCTAssertEqual(service.previewSingle(source: source, newName: "").status, .invalid)
        XCTAssertEqual(service.previewSingle(source: source, newName: "source.txt").status, .unchanged)
    }

    func testRenameEntryPointsKeepSingleAndBatchFlowsSeparate() async throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("selected.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data())
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]

        model.openSingleRenameSheet()
        XCTAssertTrue(model.showSingleRenameSheet)
        XCTAssertFalse(model.showBatchRenameSheet)
        XCTAssertEqual(model.singleRenameSource, source.standardizedFileURL)

        model.showSingleRenameSheet = false
        model.openBatchRenameSheet()
        XCTAssertTrue(model.showBatchRenameSheet)
        XCTAssertFalse(model.showSingleRenameSheet)
        XCTAssertEqual(model.renameSources, [source.standardizedFileURL])
    }

    func testBatchRenamePreviewMarksUnchangedDestinationInDuplicatePlanAsConflict() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("a.txt")
        let second = directory.appendingPathComponent("b.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("A".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("B".utf8))

        let service = BatchRenameService(history: OperationHistory())
        let plan = try service.preview(sources: [first, second], pattern: "^a", replacement: "b")

        XCTAssertEqual(plan.map(\.status), [.conflict, .conflict])
        XCTAssertThrowsError(try service.apply(plan))
        XCTAssertEqual(String(data: try Data(contentsOf: first), encoding: .utf8), "A")
        XCTAssertEqual(String(data: try Data(contentsOf: second), encoding: .utf8), "B")
    }

    func testBatchRenameRollsBackCommitFailureWithoutTemporaryResidue() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("one.txt")
        let second = directory.appendingPathComponent("two.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("one".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("two".utf8))

        let service = BatchRenameService(history: OperationHistory(), renameExclusively: renameHook { source, target, rename in
            target.lastPathComponent == "renamed_two.txt" && source.lastPathComponent == "two.txt" ? EIO : rename()
        })
        let plan = try service.preview(
            sources: [first, second],
            pattern: "^(.*)\\.txt$",
            replacement: "renamed_$1.txt"
        )

        XCTAssertThrowsError(try service.apply(plan))
        XCTAssertEqual(String(data: try Data(contentsOf: first), encoding: .utf8), "one")
        XCTAssertEqual(String(data: try Data(contentsOf: second), encoding: .utf8), "two")
        let residue = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [],
            options: []
        ).filter { $0.lastPathComponent.hasPrefix(".mfm-rename-") }
        XCTAssertTrue(residue.isEmpty)
    }

    func testBatchRenameReportsRollbackFailureWhenReturnMoveFails() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("one.txt")
        let second = directory.appendingPathComponent("two.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("one".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("two".utf8))

        let service = BatchRenameService(history: OperationHistory(), renameExclusively: renameHook { source, target, rename in
            if target.lastPathComponent == "renamed_two.txt", source.lastPathComponent == "two.txt" { return EIO }
            return target.lastPathComponent == "one.txt" ? EEXIST : rename()
        })
        let plan = try service.preview(
            sources: [first, second],
            pattern: "^(.*)\\.txt$",
            replacement: "renamed_$1.txt"
        )

        do {
            _ = try service.apply(plan)
            XCTFail("Expected a rollback failure")
        } catch let error as FileManagerError {
            guard case .rollbackFailed(let path) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(path, directory.appendingPathComponent("renamed_one.txt"))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("renamed_one.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testBatchRenameSwapsCycleAndRestoresContentsOnUndo() throws {
        let directory = try temporaryDirectory()
        let fileA = directory.appendingPathComponent("A.txt")
        let fileB = directory.appendingPathComponent("B.txt")
        try Data("alpha-content".utf8).write(to: fileA)
        try Data("beta-content".utf8).write(to: fileB)

        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        let plan = try service.preview(sources: [fileA, fileB], pattern: "^(A|B)\\.txt$", replacement: "$1.txt")
        XCTAssertEqual(plan.map(\.status), [.unchanged, .unchanged])

        let swapPlan = [
            RenamePlanItem(original: fileA.standardizedFileURL, candidate: fileB.standardizedFileURL, status: .ready),
            RenamePlanItem(original: fileB.standardizedFileURL, candidate: fileA.standardizedFileURL, status: .ready)
        ]
        XCTAssertEqual(try service.apply(swapPlan), 2)
        XCTAssertEqual(String(data: try Data(contentsOf: fileA), encoding: .utf8), "beta-content")
        XCTAssertEqual(String(data: try Data(contentsOf: fileB), encoding: .utf8), "alpha-content")

        try history.undo()
        XCTAssertEqual(String(data: try Data(contentsOf: fileA), encoding: .utf8), "alpha-content")
        XCTAssertEqual(String(data: try Data(contentsOf: fileB), encoding: .utf8), "beta-content")
    }
}
