import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Operations on links, and links that occupy a destination. Uses only disposable files and APIs
/// that also exist without the fix for #166. Nothing here can reach the real Trash, see `LinkFixture`.
@MainActor
final class BrokenSymlinkTests: XCTestCase {
    // MARK: Rename

    func testRenameOfOneLinkAndUndo() throws {
        for kind in LinkKind.allCases {
            let f = try fixture(), link = try f.makeLink(kind)
            let before = f.tree, history = OperationHistory(), service = BatchRenameService(history: history)
            let plan = service.previewSingle(source: link, newName: "renamed")
            XCTAssertEqual(plan.status, .ready, "\(kind)")
            XCTAssertEqual(try service.apply([plan]), 1, "\(kind)")
            XCTAssertEqual(f.tree, before.moving("left/link", to: "left/renamed"), "\(kind)")
            try history.undo()
            XCTAssertEqual(f.tree, before, "\(kind)")
        }
    }

    func testBatchRenameOfLinksAndUndo() throws {
        let f = try fixture(), links = try LinkKind.allCases.map { try f.makeLink($0, named: "\($0)") }
        let before = f.tree, history = OperationHistory(), service = BatchRenameService(history: history)
        let plan = try service.previewAffixes(sources: links, prefix: "new-", suffix: "")
        XCTAssertEqual(plan.map(\.status), links.map { _ in .ready })
        XCTAssertEqual(try service.apply(plan), links.count)
        XCTAssertEqual(f.tree, LinkKind.allCases.reduce(before) { $0.moving("left/\($1)", to: "left/new-\($1)") })
        try history.undo()
        XCTAssertEqual(f.tree, before)
    }

    func testRenameCanSwapABrokenLinkWithAFile() throws {
        let f = try fixture(), link = try f.makeLink(.broken), file = try f.write("file", to: "left/file")
        let before = f.tree, history = OperationHistory(), service = BatchRenameService(history: history)
        XCTAssertEqual(try service.apply([
            RenamePlanItem(original: link, candidate: file, status: .ready),
            RenamePlanItem(original: file, candidate: link, status: .ready)
        ]), 2)
        XCTAssertEqual(f.tree["left/link"], before["left/file"])
        XCTAssertEqual(f.tree["left/file"], before["left/link"])
        XCTAssertEqual(f.names("left"), ["file", "link"])
        try history.undo()
        XCTAssertEqual(f.tree, before)
    }

    func testRenameNeverReplacesABrokenLink() throws {
        let f = try fixture(), service = BatchRenameService(history: OperationHistory())
        let file = try f.write("file", to: "left/file")
        let single = service.previewSingle(source: file, newName: "link")
        let batch = try service.preview(sources: [file], pattern: "^file$", replacement: "link")
        XCTAssertEqual([single.status, batch[0].status], [.ready, .ready])
        try f.makeLink(.broken)
        let before = f.tree
        XCTAssertEqual(service.previewSingle(source: file, newName: "link").status, .conflict)
        XCTAssertEqual(try service.preview(sources: [file], pattern: "^file$", replacement: "link")[0].status, .conflict)
        // The link appeared after both previews.
        for plan in [[single], batch] {
            XCTAssertThrowsError(try service.apply(plan)) { assertDestinationExists($0, "link") }
            XCTAssertEqual(f.tree, before)
        }
    }

    func testFailedRenameReturnsABrokenLink() throws {
        for failsInSnapshot in [false, true] {
            let f = try fixture(), link = try f.makeLink(.broken), file = try f.write("file", to: "left/zfile")
            let before = f.tree, history = OperationHistory()
            let service = BatchRenameService(history: history, renameExclusively: renameHook { _, target, rename in
                !failsInSnapshot && target.lastPathComponent == "new-zfile" ? EIO : rename()
            }, captureSnapshot: failsInSnapshot ? { _ in throw InjectedLinkError() } : nil)
            let plan = try service.previewAffixes(sources: [link, file], prefix: "new-", suffix: "")
            XCTAssertThrowsError(try service.apply(plan)) { error in
                if failsInSnapshot { return XCTAssertTrue(error is InjectedLinkError, "\(error)") }
                guard case .moveFailed(let item, EIO)? = error as? FileManagerError else { return XCTFail("\(error)") }
                XCTAssertEqual(item.lastPathComponent, "zfile")
            }
            XCTAssertEqual(f.tree, before)
            XCTAssertFalse(history.canUndo)
        }
    }

    /// A link appears at an original name while the rename runs, and the rename then fails.
    func testRenameRollbackNeverReplacesABrokenLink() throws {
        for isStaged in [false, true] {
            let f = try fixture(), first = try f.write("first", to: "left/first"), second = try f.write("second", to: "left/second")
            let occupied = isStaged ? second : first
            let before = f.tree
            var attempts: [String] = [], hasFailed = false
            let service = BatchRenameService(history: OperationHistory(), renameExclusively: renameHook { _, target, rename in
                if target.lastPathComponent == (isStaged ? "second" : "new-second"), !hasFailed {
                    hasFailed = true
                    XCTAssertEqual(Darwin.symlink("missing", occupied.path), 0)
                    return EIO
                }
                attempts.append(target.lastPathComponent)
                return rename()
            })
            let plan = isStaged ? [
                RenamePlanItem(original: second, candidate: first, status: .ready),
                RenamePlanItem(original: first, candidate: second, status: .ready)
            ] : try service.previewAffixes(sources: [first, second], prefix: "new-", suffix: "")
            XCTAssertThrowsError(try service.apply(plan)) { assertRollbackFailed($0) }
            XCTAssertEqual(f.text(occupied), "missing")
            XCTAssertEqual(attempts.filter { $0 == occupied.lastPathComponent }, [], "The rollback tried to use the occupied name")
            // Both files still exist, and only the other one is back.
            let after = f.tree, name = occupied.lastPathComponent
            XCTAssertEqual(after.filter { $0.key.hasPrefix("left/") && $0.value == before["left/\(name)"] }.count, 1)
            let other = isStaged ? "left/first" : "left/second"
            XCTAssertEqual(after[other], before[other])
            XCTAssertEqual(f.names("left").count, 3)
        }
    }

    func testRenameUndoNeverReplacesABrokenLink() throws {
        let f = try fixture(), file = try f.write("file", to: "left/file")
        let history = OperationHistory(), service = BatchRenameService(history: history)
        try service.apply([service.previewSingle(source: file, newName: "renamed")])
        try f.symlink("missing", at: file)
        let before = f.tree
        XCTAssertThrowsError(try history.undo()) { assertDestinationExists($0, "file") }
        XCTAssertEqual(f.tree, before)
        XCTAssertTrue(history.canUndo)
    }

    /// A name that cannot be checked counts as occupied. A name that is too long is not occupied,
    /// so the rename itself still reports it.
    func testRenameWhenANameCannotBeChecked() throws {
        let f = try fixture(), file = try f.write("file", to: "left/file")
        let service = BatchRenameService(history: OperationHistory())
        let before = f.tree

        let long = service.previewSingle(source: file, newName: String(repeating: "x", count: 300))
        XCTAssertEqual(long.status, .ready)
        XCTAssertThrowsError(try service.apply([long])) {
            if case FileManagerError.destinationExists = $0 { XCTFail("A name that is too long is not occupied") }
        }
        XCTAssertEqual(f.tree, before)

        let plan = service.previewSingle(source: file, newName: "renamed")
        XCTAssertEqual(chmod(f.url("left").path, 0o600), 0)
        defer { chmod(f.url("left").path, 0o700) }
        XCTAssertEqual(service.previewSingle(source: file, newName: "renamed").status, .conflict)
        XCTAssertThrowsError(try service.apply([plan])) { assertSourceMissing($0, "file") }
        chmod(f.url("left").path, 0o700)
        XCTAssertEqual(f.tree, before)
    }

    // MARK: Copy

    func testCopyOfALinkAndUndo() async throws {
        for kind in LinkKind.allCases {
            for isAsync in [false, true] {
                let f = try fixture(), link = try f.makeLink(kind), before = f.tree, history = OperationHistory()
                try await f.copy([link], history: history, isAsync: isAsync)
                let copy = f.url("right/link")
                XCTAssertEqual(f.text(copy), f.text(link), "\(kind), async \(isAsync)")
                XCTAssertEqual(f.tree.filter { $0.key != "right/link" }, before, "\(kind), async \(isAsync)")
                try history.undo()
                XCTAssertEqual(f.tree, before, "\(kind), async \(isAsync)")
            }
        }
    }

    func testFailedCopyRemovesOnlyTheCopiedLink() async throws {
        for kind in LinkKind.allCases {
            for isAsync in [false, true] {
                let f = try fixture(), link = try f.makeLink(kind), second = try f.write("new", to: "left/second")
                try f.write("existing", to: "right/second")
                let before = f.tree, history = OperationHistory()
                let error = await f.error { try await f.copy([link, second], history: history, isAsync: isAsync) }
                assertDestinationExists(error, "second")
                XCTAssertEqual(f.tree, before, "\(kind), async \(isAsync)")
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testCopyNeverReplacesABrokenLink() async throws {
        for isAsync in [false, true] {
            for kind in [nil] + LinkKind.allCases.map(Optional.some) {
                let f = try fixture()
                let source = try kind.map { try f.makeLink($0) } ?? f.write("file", to: "left/link")
                try f.symlink("occupied", at: f.url("right/link"))
                let before = f.tree
                let error = await f.error { try await f.copy([source], history: OperationHistory(), isAsync: isAsync) }
                assertDestinationExists(error, "link")
                XCTAssertEqual(f.tree, before, "\(String(describing: kind)), async \(isAsync)")
            }
        }
    }

    /// The user confirms the collision with a broken link.
    func testConfirmedCollisionWithABrokenLink() async throws {
        for choice in [CopyConflictChoice.skip, .keepBoth, .replace] {
            let f = try fixture(), source = try f.makeLink(.broken), occupied = f.url("right/link")
            try f.symlink("occupied", at: occupied)
            let before = f.tree, history = OperationHistory()
            _ = try await f.operations(history).copyAsync([source], to: f.url("right"), progress: { _ in },
                                                          resolveConflict: { _, _ in .init(choice: choice) })
            switch choice {
            case .skip:
                XCTAssertEqual(f.tree, before)
                XCTAssertFalse(history.canUndo)
                continue
            case .keepBoth:
                XCTAssertEqual(f.tree.filter { $0.key != "right/link (2)" }, before)
                XCTAssertEqual(f.text(f.url("right/link (2)")), f.text(source))
            default:
                XCTAssertEqual(f.text(occupied), f.text(source))
                XCTAssertEqual(f.tree["trash/link"], before["right/link"])
                XCTAssertEqual(f.names("right"), ["link"])
            }
            try history.undo()
            XCTAssertEqual(f.tree, before, "\(choice)")
        }
    }

    // MARK: Move

    func testMoveOfALinkAndUndo() async throws {
        for kind in LinkKind.allCases {
            for isAsync in [false, true] {
                let f = try fixture(), link = try f.makeLink(kind), before = f.tree, history = OperationHistory()
                try await f.move([link], history: history, isAsync: isAsync)
                XCTAssertEqual(f.tree, before.moving("left/link", to: "right/link"), "\(kind), async \(isAsync)")
                try history.undo()
                XCTAssertEqual(f.tree, before, "\(kind), async \(isAsync)")
            }
        }
    }

    func testFailedMoveReturnsTheLink() async throws {
        for kind in LinkKind.allCases {
            for isAsync in [false, true] {
                let f = try fixture(), link = try f.makeLink(kind), second = try f.write("new", to: "left/second")
                try f.symlink("occupied", at: f.url("right/second"))
                let before = f.tree, history = OperationHistory()
                let error = await f.error { try await f.move([link, second], history: history, isAsync: isAsync) }
                XCTAssertNotNil(error)
                switch error as? FileManagerError {
                case .sourceMissing?, .rollbackFailed?, .unsafeDestination?:
                    XCTFail("\(kind), async \(isAsync): \(String(describing: error))")
                default: break
                }
                XCTAssertEqual(f.tree, before, "\(kind), async \(isAsync)")
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testMoveNeverReplacesABrokenLink() async throws {
        for isAsync in [false, true] {
            for kind in [nil] + LinkKind.allCases.map(Optional.some) {
                let f = try fixture()
                let source = try kind.map { try f.makeLink($0) } ?? f.write("file", to: "left/link")
                try f.symlink("occupied", at: f.url("right/link"))
                let before = f.tree
                let error = await f.error { try await f.move([source], history: OperationHistory(), isAsync: isAsync) }
                XCTAssertEqual(f.tree, before, "\(String(describing: kind)), async \(isAsync)")
                assertDestinationExists(error, "link")
            }
        }
    }

    /// A broken link appears at the original name of an item that was already moved.
    func testMoveRollbackNeverReplacesABrokenLink() async throws {
        for isAsync in [false, true] {
            let f = try fixture(), file = try f.write("file", to: "left/file")
            let before = f.tree
            let error = await f.error {
                if isAsync {
                    _ = try await FileOperationEngine.move([file], to: f.url("right"), progress: { _ in }, fault: { event, source, _ in
                        guard event == "afterMove" else { return }
                        try f.symlink("missing", at: source)
                        throw InjectedLinkError()
                    })
                } else {
                    try f.operations(OperationHistory(), captureSnapshot: { _ in
                        try f.symlink("missing", at: file)
                        throw InjectedLinkError()
                    }).move([file], to: f.url("right"))
                }
            }
            assertRollbackFailed(error)
            XCTAssertEqual(f.text(file), "missing")
            XCTAssertEqual(f.tree["right/file"], before["left/file"])
            XCTAssertEqual([f.names("left"), f.names("right")], [["file"], ["file"]])
        }
    }

    func testMoveUndoNeverReplacesABrokenLink() async throws {
        for isAsync in [false, true] {
            let f = try fixture(), file = try f.write("file", to: "left/file"), history = OperationHistory()
            try await f.move([file], history: history, isAsync: isAsync)
            try f.symlink("missing", at: file)
            let before = f.tree
            XCTAssertThrowsError(try history.undo()) { assertDestinationExists($0, "file") }
            XCTAssertEqual(f.tree, before, "async \(isAsync)")
            XCTAssertTrue(history.canUndo)
        }
    }

    // MARK: Trash

    func testTrashOfALinkAndUndo() throws {
        for kind in LinkKind.allCases {
            let f = try fixture(), link = try f.makeLink(kind), before = f.tree, history = OperationHistory()
            try f.operations(history).trash([link])
            XCTAssertEqual(f.tree, before.moving("left/link", to: "trash/link"), "\(kind)")
            try history.undo()
            XCTAssertEqual(f.tree, before, "\(kind)")
        }
    }

    func testFailedTrashReturnsTheLink() throws {
        for kind in LinkKind.allCases {
            let f = try fixture(), link = try f.makeLink(kind), before = f.tree, history = OperationHistory()
            XCTAssertThrowsError(try f.operations(history).trash([link, f.url("left/missing")])) {
                assertSourceMissing($0, "missing")
            }
            XCTAssertEqual(f.tree, before, "\(kind)")
            XCTAssertFalse(history.canUndo)
        }
    }

    func testTrashRollbackAndUndoNeverReplaceABrokenLink() throws {
        for isUndo in [false, true] {
            let f = try fixture(), file = try f.write("file", to: "left/file"), second = try f.write("second", to: "left/second")
            let before = f.tree, history = OperationHistory()
            if isUndo {
                try f.operations(history).trash([file])
                try f.symlink("missing", at: file)
                XCTAssertThrowsError(try history.undo()) { assertDestinationExists($0, "file") }
                XCTAssertTrue(history.canUndo)
            } else {
                let operations = f.operations(history, beforeTrash: { item in
                    guard item.lastPathComponent == "second" else { return }
                    try f.symlink("missing", at: file)
                    throw InjectedLinkError()
                })
                XCTAssertThrowsError(try operations.trash([file, second])) { assertRollbackFailed($0) }
                XCTAssertFalse(history.canUndo)
            }
            XCTAssertEqual(f.text(file), "missing")
            XCTAssertEqual(f.tree["trash/file"], before["left/file"])
            XCTAssertEqual(f.tree["left/second"], before["left/second"])
        }
    }

    func testTrashWithoutAReturnedLocationIsStillAnError() throws {
        let f = try fixture(), file = try f.write("file", to: "left/file"), before = f.tree, history = OperationHistory()
        let operations = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { _ in nil }))
        XCTAssertThrowsError(try operations.trash([file])) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileNoSuchFile) }
        XCTAssertEqual(f.tree, before)
        XCTAssertFalse(history.canUndo)
    }

    private func fixture() throws -> LinkFixture {
        let fixture = try LinkFixture()
        addTeardownBlock { fixture.remove() }
        return fixture
    }

    private func assertDestinationExists(_ error: Error?, _ name: String, line: UInt = #line) {
        let expected = FileManagerError.destinationExists(URL(fileURLWithPath: "/" + name)).localizedDescription
        let message = (error as? LocalCopyExecutionFailure)?.message ?? error?.localizedDescription
        XCTAssertEqual(message, expected, line: line)
    }

    private func assertSourceMissing(_ error: Error?, _ name: String, line: UInt = #line) {
        guard case .sourceMissing(let url)? = error as? FileManagerError, url.lastPathComponent == name else {
            return XCTFail("Unexpected error: \(String(describing: error))", line: line)
        }
    }

    private func assertRollbackFailed(_ error: Error?, line: UInt = #line) {
        guard case .rollbackFailed? = error as? FileManagerError else {
            return XCTFail("Unexpected error: \(String(describing: error))", line: line)
        }
    }
}

struct InjectedLinkError: Error {}

enum LinkKind: CaseIterable {
    case broken, brokenRelative, file, folder
}

/// What `lstat` and `readlink` find at each path below the fixture. Nothing follows a link.
typealias LinkTree = [String: String]

extension LinkTree {
    func moving(_ path: String, to newPath: String) -> Self {
        var tree = self
        tree[newPath] = tree.removeValue(forKey: path)
        return tree
    }
}

/// Two folders, link targets outside of them, and the only Trash that `operations` can use.
/// The root has no links in its path.
final class LinkFixture: @unchecked Sendable {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("RCLinks-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        let real = try XCTUnwrap(realpath(base.path, nil))
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        for folder in ["left", "right", "trash", "targets/folder"] {
            try FileManager.default.createDirectory(at: url(folder), withIntermediateDirectories: true)
        }
        try write("target file", to: "targets/file")
        try write("target child", to: "targets/folder/child")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// Never looks at the disk, unlike `appendingPathComponent` without `isDirectory`.
    func url(_ path: String) -> URL { URL(fileURLWithPath: root.path + "/" + path, isDirectory: false) }

    /// A panel opens a folder with a URL that ends with a slash.
    func folder(_ path: String) -> URL { URL(fileURLWithPath: root.path + "/" + path, isDirectory: true) }

    @discardableResult
    func write(_ contents: String, to path: String) throws -> URL {
        try Data(contents.utf8).write(to: url(path), options: .withoutOverwriting)
        return url(path)
    }

    func symlink(_ text: String, at url: URL) throws {
        guard Darwin.symlink(text, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    @discardableResult
    func makeLink(_ kind: LinkKind, named name: String = "link") throws -> URL {
        let link = url("left/" + name)
        switch kind {
        case .broken: try symlink(url("targets/missing").path, at: link)
        case .brokenRelative: try symlink("../targets/missing", at: link)
        case .file: try symlink(url("targets/file").path, at: link)
        case .folder: try symlink(url("targets/folder").path, at: link)
        }
        return link
    }

    func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    func text(_ url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = readlink(url.path, &buffer, buffer.count)
        return length < 0 ? nil : String(decoding: buffer.prefix(length), as: UTF8.self)
    }

    func names(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url(path).path)) ?? ["unreadable"]).sorted()
    }

    /// Every item with its inode, and the text of a link or the contents of a file.
    var tree: LinkTree {
        var tree: LinkTree = [:]
        func add(_ path: String) {
            for name in names(path) {
                let item = path.isEmpty ? name : path + "/" + name
                var info = stat()
                guard lstat(url(item).path, &info) == 0 else { tree[item] = "unreadable"; continue }
                switch info.st_mode & S_IFMT {
                case mode_t(S_IFLNK): tree[item] = "\(info.st_ino) link \(text(url(item)) ?? "unreadable")"
                case mode_t(S_IFDIR):
                    tree[item] = "\(info.st_ino) folder"
                    add(item)
                default: tree[item] = "\(info.st_ino) file \((try? String(contentsOf: url(item), encoding: .utf8)) ?? "unreadable")"
                }
            }
        }
        add("")
        return tree
    }

    /// Every test uses these operations or passes its own Trash, so none can reach the real one.
    @MainActor
    func operations(_ history: OperationHistory, captureSnapshot: ((URL) throws -> FileTreeSnapshot)? = nil,
                    beforeTrash: @escaping @Sendable (URL) throws -> Void = { _ in }) -> SafeFileOperations {
        SafeFileOperations(history: history, captureSnapshot: captureSnapshot, calls: FileOperationCalls(trash: { item in
            try beforeTrash(item)
            let trashed = self.url("trash/" + item.lastPathComponent)
            guard renamex_np(item.path, trashed.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return trashed
        }))
    }

    @MainActor
    func copy(_ sources: [URL], history: OperationHistory, isAsync: Bool) async throws {
        let operations = operations(history)
        if isAsync { _ = try await operations.copyAsync(sources, to: url("right"), progress: { _ in }) }
        else { try operations.copy(sources, to: url("right")) }
    }

    @MainActor
    func move(_ sources: [URL], history: OperationHistory, isAsync: Bool) async throws {
        let operations = operations(history)
        if isAsync { try await operations.moveAsync(sources, to: url("right"), progress: { _ in }) }
        else { try operations.move(sources, to: url("right")) }
    }

    @MainActor
    func error(_ body: @MainActor () async throws -> Void) async -> Error? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }
}
