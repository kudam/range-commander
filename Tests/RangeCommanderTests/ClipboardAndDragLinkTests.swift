@preconcurrency import AppKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Command-C / Command-V and drags between panels with links and with folders opened through a
/// link (#186). Only disposable fixtures, a pasteboard with a unique name and an isolated Trash are
/// used. Drags are tested through the planner, the coordinator callbacks and submit, never with
/// mouse or drag events.
@MainActor
final class ClipboardAndDragLinkTests: XCTestCase {
    private let linkNames = ["file-link", "folder-link", "broken-link"]

    // MARK: Clipboard

    func testPasteCopiesOrMovesLinksAsLinksAmongOtherItems() async throws {
        for operation in [ClipboardFileOperation.copy, .move] {
            let f = try fixture()
            let selection = try mixedSelection(f)
            let before = f.tree
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let model = makeModel(board)

            try FileClipboard.copy(selection, to: board)
            let request = try FileClipboard.request(from: board, target: endpoint(model, f.folder("right")),
                                                    operation: operation)
            XCTAssertTrue(model.submitClipboardFileOperation(request), "\(operation)")
            try await waitForMutation(model)

            XCTAssertNil(model.errorMessage, "\(operation)")
            assertTransferred(f, before: before, from: "left", to: "right", moved: operation == .move,
                              "\(operation)")
            model.undo()
            try await waitForMutation(model)
            XCTAssertEqual(f.tree, before, "Undo of \(operation)")
        }
    }

    func testPasteWorksFromAndIntoFoldersOpenedThroughLinks() async throws {
        for operation in [ClipboardFileOperation.copy, .move] {
            let f = try fixture()
            _ = try mixedSelection(f)
            try aliases(f)
            let selection = ["plain"] + linkNames
            let before = f.tree
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let model = makeModel(board)

            try FileClipboard.copy(selection.map { f.url("left-alias/" + $0) }, to: board)
            let request = try FileClipboard.request(from: board, target: endpoint(model, f.folder("right-alias")),
                                                    operation: operation)
            XCTAssertTrue(model.submitClipboardFileOperation(request), "\(operation)")
            try await waitForMutation(model)

            XCTAssertNil(model.errorMessage, "\(operation)")
            assertTransferred(f, before: before, from: "left", to: "right", moved: operation == .move,
                              "\(operation)")
            model.undo()
            try await waitForMutation(model)
            XCTAssertEqual(f.tree, before, "Undo of \(operation)")
        }
    }

    func testPasteOfALinkNeverOverwritesAnExistingItem() async throws {
        for operation in [ClipboardFileOperation.copy, .move] {
            let f = try fixture()
            let link = try f.makeLink(.file, named: "file-link")
            try f.write("existing", to: "right/file-link")
            let before = f.tree
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let model = makeModel(board, resolver: { _, _ in CopyConflictDecision(choice: .skip) })

            try FileClipboard.copy([link], to: board)
            let request = try FileClipboard.request(from: board, target: endpoint(model, f.folder("right")),
                                                    operation: operation)
            XCTAssertTrue(model.submitClipboardFileOperation(request), "\(operation)")
            try await waitForMutation(model)

            XCTAssertEqual(f.tree, before, "\(operation)")
            XCTAssertEqual(try String(contentsOf: f.url("right/file-link"), encoding: .utf8), "existing")
        }
    }

    func testCommandCRefusalNamesTheItemAndTheReason() throws {
        let f = try fixture()
        let plain = try f.write("plain", to: "left/plain")
        let pipe = f.url("left/named-pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        XCTAssertThrowsError(try FileClipboard.copy([plain, pipe], to: board)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("named-pipe"), message)
            XCTAssertNotEqual(message, L10n.string("clipboard.error.unsupported"), "The reason is not about pasting")
        }
    }

    // MARK: Drag between panels

    func testDragCopiesOrMovesLinksThroughFoldersOpenedThroughLinks() async throws {
        for modifiers in [FileDropModifiers(command: false, option: true), FileDropModifiers()] {
            let f = try fixture()
            _ = try mixedSelection(f)
            try aliases(f)
            let before = f.tree
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let model = makeModel(board)
            let sources = try (["plain"] + linkNames).map { name in
                try dragSource(model, directory: f.folder("left-alias"), url: f.url("left-alias/" + name))
            }

            let request = try XCTUnwrap(FileDropPlanner.makeRequest(
                sources: sources, target: endpoint(model, f.folder("right-alias")),
                targetDirectory: f.folder("right-alias"), modifiers: modifiers, sourceOperationMask: [.copy, .move]
            ), "\(modifiers)")
            let moves = request.action == .move
            XCTAssertEqual(moves, !modifiers.option)
            XCTAssertTrue(model.submitInternalFileDrop(request))
            try await waitForMutation(model)

            XCTAssertNil(model.errorMessage, "\(modifiers)")
            assertTransferred(f, before: before, from: "left", to: "right", moved: moves, "\(modifiers)")
            model.undo()
            try await waitForMutation(model)
            XCTAssertEqual(f.tree, before, "Undo of \(request.action)")
        }
    }

    func testDragMoveOfALinkNeverOverwritesAnExistingItem() async throws {
        let f = try fixture()
        try f.makeLink(.folder, named: "folder-link")
        try f.write("existing", to: "right/folder-link")
        let before = f.tree
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = makeModel(board, resolver: { _, _ in CopyConflictDecision(choice: .skip) })
        let source = try dragSource(model, directory: f.folder("left"), url: f.url("left/folder-link"))

        let request = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [source], target: endpoint(model, f.folder("right")), targetDirectory: f.folder("right"),
            modifiers: FileDropModifiers(command: true, option: false), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertTrue(model.submitInternalFileDrop(request))
        try await waitForMutation(model)

        XCTAssertEqual(f.tree, before)
        XCTAssertEqual(try String(contentsOf: f.url("right/folder-link"), encoding: .utf8), "existing")
    }

    func testRefusedDragNamesTheItemAndTheReason() async throws {
        let f = try fixture()
        try FileManager.default.createDirectory(at: f.url("left/outer/inner"), withIntermediateDirectories: true)
        let pipe = f.url("left/named-pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        let cases: [(url: URL, target: URL, name: String)] = [
            (f.url("left/outer"), f.folder("left/outer/inner"), "outer"),
            (pipe, f.folder("right"), "named-pipe"),
        ]
        for (url, target, name) in cases {
            let source = InternalFileDropSource(panelID: .left, tabID: UUID(), directory: f.folder("left"),
                                                capability: .localFilesystem, url: url,
                                                identity: try FileObjectIdentity.capture(at: url))
            let token = InternalFileDragRegistry.register(source)
            defer { InternalFileDragRegistry.remove([token]) }
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
            XCTAssertTrue(pasteboard.writeObjects([item]))
            let info = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: pasteboard)
            var messages: [String] = []
            var submitted = 0
            let coordinator = FileTableView.Coordinator(
                entries: [],
                selection: [],
                selectionBinding: .constant([]),
                dropEndpoint: FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: target,
                                                    capability: .localFilesystem),
                onInternalDrop: { _ in submitted += 1; return true },
                onExternalDropRejected: { messages.append($0) },
                onActivate: {},
                onOpen: { _ in }
            )
            let table = NSTableView()
            table.dataSource = coordinator
            table.delegate = coordinator
            table.reloadData()

            XCTAssertNotEqual(coordinator.tableView(table, validateDrop: info, proposedRow: 0, proposedDropOperation: .on),
                              [], "The drop is let through so that its refusal can be explained (\(name))")
            XCTAssertFalse(coordinator.tableView(table, acceptDrop: info, row: 0, dropOperation: .on), name)
            try await waitUntil("refusal of \(name)") { !messages.isEmpty }
            XCTAssertEqual(submitted, 0)
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages.first?.contains(name) == true, messages.first ?? "")
        }
    }

    // MARK: Helpers

    private func fixture() throws -> LinkFixture {
        let fixture = try LinkFixture()
        addTeardownBlock { fixture.remove() }
        return fixture
    }

    /// A file between three links in `left`: to a file, to a folder and a broken one.
    private func mixedSelection(_ f: LinkFixture) throws -> [URL] {
        let plain = try f.write("plain", to: "left/plain")
        return [try f.makeLink(.file, named: linkNames[0]), plain,
                try f.makeLink(.folder, named: linkNames[1]), try f.makeLink(.broken, named: linkNames[2])]
    }

    /// `left-alias` and `right-alias` lead to `left` and `right`.
    private func aliases(_ f: LinkFixture) throws {
        for name in ["left", "right"] {
            try f.symlink(f.url(name).path, at: f.url(name + "-alias"))
        }
    }

    private func makeModel(_ board: NSPasteboard, resolver: CopyConflictResolver? = nil) -> AppModel {
        let defaults = try! isolatedTestDefaults().defaults
        defaults.set(false, forKey: "confirmCopyAndMove")
        return AppModel(previewService: InertPreviewService(), userDefaults: defaults,
                        fileClipboardPasteboard: board, copyConflictResolver: resolver,
                        fileOperationCalls: isolatedTrashCalls())
    }

    private func endpoint(_ model: AppModel, _ directory: URL) -> FileTableDropEndpoint {
        FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id, directory: directory,
                              capability: .localFilesystem)
    }

    /// What the table registers when a drag of `url` starts in the left panel.
    private func dragSource(_ model: AppModel, directory: URL, url: URL) throws -> InternalFileDropSource {
        InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id, directory: directory,
                               capability: .localFilesystem, url: url,
                               identity: try FileObjectIdentity.capture(at: url))
    }

    private func waitForMutation(_ model: AppModel) async throws {
        try await waitUntil("file mutation to finish") { !model.isMutationBusy && model.queuedFileOperations.isEmpty }
    }

    /// `plain` and the links are in `to`, each link with its own text; link targets are untouched,
    /// and a link to a folder stays a link. A move leaves nothing in `from`.
    private func assertTransferred(_ f: LinkFixture, before: LinkTree, from: String, to: String, moved: Bool,
                                   _ message: String, line: UInt = #line) {
        let after = f.tree
        let names = ["plain"] + linkNames
        XCTAssertEqual(f.names(to), names.sorted(), message, line: line)
        for name in linkNames {
            var info = stat()
            XCTAssertEqual(lstat(f.url(to + "/" + name).path, &info), 0, "\(message): \(name)", line: line)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK, "\(message): \(name) is a link", line: line)
            XCTAssertEqual(f.text(f.url(to + "/" + name)), before["\(from)/\(name)"].flatMap { $0.components(separatedBy: " link ").last },
                           "\(message): \(name) keeps its text", line: line)
        }
        XCTAssertEqual(try? String(contentsOf: f.url(to + "/plain"), encoding: .utf8), "plain", message, line: line)
        XCTAssertEqual(after.filter { $0.key.hasPrefix("targets") }, before.filter { $0.key.hasPrefix("targets") },
                       "\(message): link targets are untouched", line: line)
        XCTAssertEqual(f.names(from), moved ? [] : names.sorted(), message, line: line)
        if moved {
            for name in names {
                XCTAssertEqual(after["\(to)/\(name)"], before["\(from)/\(name)"], "\(message): \(name) moved", line: line)
            }
        }
    }
}
