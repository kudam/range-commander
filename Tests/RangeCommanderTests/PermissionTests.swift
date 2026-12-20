import AppKit
import Darwin
import XCTest
@testable import RangeCommander

final class PermissionTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RC126-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func file(_ root: URL, _ name: String, mode: mode_t = 0o644) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("permission fixture\n".utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, mode), 0)
        return url
    }

    /// Independent of the service's descriptor/stat implementation.
    private func statMode(_ url: URL) throws -> UInt16 {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/stat")
        process.arguments = ["-f", "%p", url.path]
        process.standardOutput = pipe
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let mode = try XCTUnwrap(UInt32(text.trimmingCharacters(in: .whitespacesAndNewlines), radix: 8))
        return UInt16(mode & 0o7777)
    }

    func testNonrecursiveChangesPreserveContentAndSpecialBitsAndRestoreUnreadableItems() throws {
        let root = try fixture()
        let readable = try file(root, "read-only", mode: 0o444)
        let unreadable = try file(root, "no-access", mode: 0)
        let special = try file(root, "special", mode: 0o1640)
        defer { _ = chmod(unreadable.path, 0o600) }
        let service = PermissionService()
        let prepared = service.prepare([readable, unreadable, special])
        XCTAssertTrue(prepared.failures.isEmpty)
        let result = service.apply(prepared.targets, mode: 0, recursive: false)
        XCTAssertEqual(result.changed, 2)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try statMode(special), 0o1000)
        for change in result.undoChanges { try service.restore(change) }
        XCTAssertEqual(try statMode(readable), 0o444)
        XCTAssertEqual(try statMode(unreadable), 0)
        XCTAssertEqual(try statMode(special), 0o1640)
        XCTAssertEqual(try Data(contentsOf: readable), Data("permission fixture\n".utf8))
        let reopened = service.apply(service.prepare([unreadable]).targets, mode: 0o600, recursive: false)
        XCTAssertEqual(reopened.changed, 1)
        XCTAssertTrue(reopened.failures.isEmpty)
        XCTAssertEqual(try statMode(unreadable), 0o600)
    }

    func testDirectoryIsNonrecursiveByDefaultAndUndoRestoresSearchPermission() throws {
        let root = try fixture()
        let directory = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(directory.path, 0o750), 0)
        let child = try file(directory, "child")
        defer { _ = chmod(directory.path, 0o750) }
        let service = PermissionService()
        let result = service.apply(service.prepare([directory]).targets, mode: 0, recursive: false)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(try statMode(directory), 0)
        try service.restore(XCTUnwrap(result.undoChanges.first))
        XCTAssertEqual(try statMode(directory), 0o750)
        XCTAssertEqual(try statMode(child), 0o644)
    }

    func testRecursivePostorderAndSymlinksNeverChangeExternalTarget() throws {
        let root = try fixture()
        let outside = try file(root, "outside", mode: 0o640)
        let tree = root.appendingPathComponent("tree")
        let nested = tree.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let child = try file(nested, "child")
        let link = tree.appendingPathComponent("external-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        defer { _ = chmod(tree.path, 0o700); _ = chmod(nested.path, 0o700); _ = chmod(child.path, 0o600) }
        let service = PermissionService()
        let result = service.apply(service.prepare([tree]).targets, mode: 0o500, recursive: true)
        XCTAssertEqual(result.changed, 3)
        XCTAssertEqual(result.failures.map(\.url), [link])
        XCTAssertTrue(result.undoChanges.isEmpty)
        for url in [tree, nested, child] { XCTAssertEqual(try statMode(url), 0o500) }
        XCTAssertEqual(try statMode(outside), 0o640)
        XCTAssertEqual(try Data(contentsOf: outside), Data("permission fixture\n".utf8))
        XCTAssertEqual(service.prepare([link]).failures.count, 1)
    }

    func testSymlinkAncestorAndReplacedSelectionAreRejected() throws {
        let root = try fixture()
        let directory = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let external = try file(directory, "item", mode: 0o640)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let service = PermissionService()
        XCTAssertTrue(service.prepare([alias.appendingPathComponent("item")]).targets.isEmpty)
        let selected = try file(root, "selected")
        let prepared = service.prepare([selected])
        try FileManager.default.removeItem(at: selected)
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: external)
        let result = service.apply(prepared.targets, mode: 0o777, recursive: false)
        XCTAssertEqual(result.changed, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try statMode(external), 0o640)
    }

    func testPerItemFailureContinuesPastLockedItem() throws {
        let root = try fixture()
        let locked = try file(root, "locked")
        let good = try file(root, "good", mode: 0o444)
        XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(locked.path, 0) }
        let service = PermissionService()
        let result = service.apply(service.prepare([locked, good]).targets, mode: 0o600, recursive: false)
        XCTAssertEqual(result.changed, 1)
        XCTAssertEqual(result.failures.map(\.url), [locked])
        XCTAssertEqual(try statMode(locked), 0o644)
        XCTAssertEqual(try statMode(good), 0o600)
    }

    func testCancellationDuringRecursionStopsNewChangesAndRetainsCompletedWork() async throws {
        let root = try fixture()
        let tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
        let children = try (0..<40).map { try file(tree, "item-\($0)") }
        let ready = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let prepared = PermissionService().prepare([tree])
        let task = Task.detached {
            PermissionService(didChange: { _ in ready.signal(); resume.wait() })
                .apply(prepared.targets, mode: 0o600, recursive: true)
        }
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
        task.cancel(); resume.signal()
        let result = await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.changed, 1)
        XCTAssertTrue(result.failures.isEmpty)
        let modes = try children.map(statMode)
        XCTAssertEqual(modes.filter { $0 == 0o600 }.count, 1)
        XCTAssertEqual(modes.filter { $0 == 0o644 }.count, 39)
        XCTAssertTrue(result.undoChanges.isEmpty)
    }

    func testUndoRejectsReplacedItemAndExternallyChangedMode() throws {
        let root = try fixture()
        let item = try file(root, "item")
        let service = PermissionService()
        let result = service.apply(service.prepare([item]).targets, mode: 0o600, recursive: false)
        let change = try XCTUnwrap(result.undoChanges.first)
        XCTAssertEqual(chmod(item.path, 0o640), 0)
        XCTAssertThrowsError(try service.restore(change))
        XCTAssertEqual(try statMode(item), 0o640)
        let original = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: item, to: original)
        _ = try file(root, "item", mode: 0o600)
        XCTAssertThrowsError(try service.restore(change))
        XCTAssertEqual(try statMode(item), 0o600)
    }

    @MainActor func testEditorSynchronizationAndApplicationUndo() async throws {
        let root = try fixture()
        let item = try file(root, "item", mode: 0o444)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let editor = try XCTUnwrap(model.makePermissionEditor(urls: [item]))
        await editor.load()
        XCTAssertFalse(editor.recursive)
        editor.setOctal("0640")
        XCTAssertTrue(editor.bits.contains(0o200))
        XCTAssertFalse(editor.bits.contains(0o004))
        editor.setBit(0o001, enabled: true)
        XCTAssertEqual(editor.octal, "641")
        editor.setOctal("888")
        XCTAssertFalse(editor.canApply)
        editor.setOctal("600")
        editor.apply()
        XCTAssertTrue(model.isChangingPermissions)
        XCTAssertThrowsError(try model.validateMutationPaths([item]))
        await editor.operation?.value
        XCTAssertTrue(editor.shouldCloseAfterSuccess)
        XCTAssertFalse(model.isChangingPermissions)
        XCTAssertTrue(model.history.canUndo)
        XCTAssertEqual(try statMode(item), 0o600)
        model.undo()
        await model.fileOperationTask?.value
        XCTAssertEqual(try statMode(item), 0o444)
    }

    @MainActor func testEditorKeepsErrorsAndRecursiveSummaryOpen() {
        let editor = PermissionEditorModel(urls: [], acquire: { _ in true }, finish: { _, _ in })
        editor.result = PermissionResult(failures: [PermissionFailure(url: URL(fileURLWithPath: "/tmp/owned"), message: "error")])
        XCTAssertFalse(editor.shouldCloseAfterSuccess)
        editor.result = PermissionResult(cancelled: true)
        XCTAssertFalse(editor.shouldCloseAfterSuccess)
        editor.recursive = true
        let identity = FileObjectIdentity(device: 0, inode: 0, kind: S_IFDIR, birthSeconds: 0, birthNanoseconds: 0)
        editor.targets = [PermissionTarget(url: URL(fileURLWithPath: "/tmp/owned"), identity: identity, mode: 0o700)]
        editor.result = PermissionResult(changed: 1)
        XCTAssertFalse(editor.shouldCloseAfterSuccess)
    }
}
