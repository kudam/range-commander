import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Every test injects a fake unmounter: no test may unmount or eject a real volume.
@MainActor
final class VolumeEjectTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let disk: URL
        let inner: URL
        let deep: URL
        let sibling: URL
        let volume: LocalVolume
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RCVolumeEjectTests-\(UUID().uuidString)")
        let disk = root.appendingPathComponent("disk")
        let inner = disk.appendingPathComponent("inner")
        let deep = inner.appendingPathComponent("deep")
        let sibling = root.appendingPathComponent("disk-two")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return Fixture(root: root, disk: disk, inner: inner, deep: deep, sibling: sibling,
                       volume: LocalVolume(url: disk, name: "Test Disk", canEject: true))
    }

    private func model(_ unmounter: FakeVolumeUnmounter) -> AppModel {
        let defaults = try! isolatedTestDefaults().defaults
        return AppModel(userDefaults: defaults, volumeUnmounter: { url in
            try await unmounter.unmount(url, onMainThread: isOnMainThread())
        })
    }

    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for app state")
    }

    private func settle(_ app: AppModel) async throws {
        try await wait { (app.leftTabs + app.rightTabs).allSatisfy { !$0.isLoading } }
    }

    /// Left: two tabs inside the volume with back and forward history there. Right: the sibling folder.
    private func openPanels(_ app: AppModel, _ f: Fixture) async throws {
        app.leftPanel.navigate(to: f.disk)
        try await settle(app)
        app.leftPanel.navigate(to: f.inner)
        try await settle(app)
        app.leftPanel.navigate(to: f.deep)
        try await settle(app)
        app.leftPanel.goBack()
        try await settle(app)
        app.createTab(in: .left)
        app.rightPanel.navigate(to: f.sibling)
        try await settle(app)
        XCTAssertEqual(app.leftTabs.count, 2)
        XCTAssertEqual(app.leftTabs[0].directory, f.inner.standardizedFileURL)
        XCTAssertTrue(app.leftTabs[0].backHistoryMenu.contains(.directory(f.disk)))
        XCTAssertTrue(app.leftTabs[0].forwardHistoryMenu.contains(.directory(f.deep)))
    }

    func testFailedEjectKeepsFoldersAndHistoryAndNamesTheVolume() async throws {
        let f = try fixture()
        let unmounter = FakeVolumeUnmounter(result: .failure(NSError(
            domain: "VolumeEjectTests", code: 16, userInfo: [NSLocalizedDescriptionKey: "The disk is in use"])))
        let app = model(unmounter)
        try await openPanels(app, f)
        let tabs = app.leftTabs + app.rightTabs
        let before = tabs.map { ($0.directory, $0.backHistoryMenu, $0.forwardHistoryMenu) }

        await app.ejectVolume(f.volume)?.value
        try await settle(app)

        XCTAssertEqual(unmounter.callCount, 1)
        for (tab, state) in zip(tabs, before) {
            XCTAssertEqual(tab.directory, state.0, "A failed eject must leave the panel in its folder")
            XCTAssertEqual(tab.backHistoryMenu, state.1, "A failed eject must keep back history")
            XCTAssertEqual(tab.forwardHistoryMenu, state.2, "A failed eject must keep forward history")
        }
        let message = try XCTUnwrap(app.errorMessage)
        XCTAssertTrue(message.contains("Test Disk"), "The error must name the volume: \(message)")
        XCTAssertTrue(message.contains("The disk is in use"), message)
        XCTAssertTrue(app.ejectingVolumeIDs.isEmpty)
    }

    func testSuccessfulEjectMovesOnlyPanelsOnTheVolumeHome() async throws {
        let f = try fixture()
        let unmounter = FakeVolumeUnmounter(result: .success(()))
        let app = model(unmounter)
        try await openPanels(app, f)

        await app.ejectVolume(f.volume)?.value
        try await settle(app)

        XCTAssertEqual(unmounter.callCount, 1)
        let home = FolderPermissionStore.userHomeDirectory.standardizedFileURL
        for tab in app.leftTabs {
            XCTAssertEqual(tab.directory, home)
            XCTAssertFalse((tab.backHistoryMenu + tab.forwardHistoryMenu).contains {
                PanelModel.isInsideVolume(URL(fileURLWithPath: $0.path), volume: f.disk)
            })
        }
        XCTAssertEqual(app.rightPanel.directory, f.sibling.standardizedFileURL)
        XCTAssertNil(app.errorMessage)
        XCTAssertTrue(app.ejectingVolumeIDs.isEmpty)
    }

    func testEjectRunsOffTheMainActorShowsProgressAndIgnoresARepeatedRequest() async throws {
        let f = try fixture()
        let unmounter = FakeVolumeUnmounter(result: nil)
        let app = model(unmounter)
        try await openPanels(app, f)

        let first = app.ejectVolume(f.volume)
        await unmounter.waitForCall()
        // The main actor is free while the unmount is suspended, and the bar can show its progress.
        XCTAssertTrue(app.ejectingVolumeIDs.contains(f.volume.id))
        let repeated = app.ejectVolume(f.volume)
        XCTAssertNil(repeated, "A repeated eject while one runs must do nothing")
        XCTAssertEqual(unmounter.mainThreadCallCount, 0, "The unmount must not run on the main thread")
        XCTAssertEqual(app.leftTabs[0].directory, f.inner.standardizedFileURL, "Panels move only after a successful eject")

        unmounter.release(.success(()))
        await first?.value
        await repeated?.value
        try await settle(app)
        XCTAssertEqual(unmounter.callCount, 1)
        XCTAssertTrue(app.ejectingVolumeIDs.isEmpty)
        XCTAssertEqual(app.leftTabs[0].directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
    }

    func testEjectIsRefusedWhileAnOperationUsesTheVolume() async throws {
        let f = try fixture()
        let source = f.inner.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let unmounter = FakeVolumeUnmounter(result: .success(()))
        let app = model(unmounter)
        try await openPanels(app, f)
        // A copy that only reads from the volume.
        let copy = QueuedFileOperation(kind: .copy, sources: [source], targetDirectory: f.sibling)
        let comparisonTask = Task<Void, Never> {}

        let cases: [(String, () -> Void, () -> Void)] = [
            ("running copy from the volume",
             { app.activeMutationFootprint = copy.mutationFootprint }, { app.activeMutationFootprint = nil }),
            ("queued copy from the volume",
             { app.queuedFileOperations = [copy] }, { app.queuedFileOperations = [] }),
            ("running Undo without recorded paths",
             { app.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .undo, completed: 0, total: 1)) },
             { app.mutationState = nil }),
            ("folder comparison scanning the volume",
             {
                 app.folderComparisonPresentation = FolderComparisonPresentation(
                     id: UUID(),
                     snapshot: FolderComparisonSnapshot(leftTabID: app.leftPanel.id, leftRoot: f.inner,
                                                        rightTabID: app.rightPanel.id, rightRoot: f.sibling),
                     status: .scanning(nil))
                 app.folderComparisonTask = comparisonTask
             },
             { app.folderComparisonTask = nil; app.folderComparisonPresentation = nil })
        ]
        for (name, start, end) in cases {
            start()
            await app.ejectVolume(f.volume)?.value
            try await settle(app)
            XCTAssertEqual(unmounter.callCount, 0, "\(name): the volume must not be unmounted")
            let message = app.errorMessage ?? ""
            XCTAssertTrue(message.contains("Test Disk"), "\(name): the refusal must name the volume: \(message)")
            XCTAssertEqual(app.leftTabs[0].directory, f.inner.standardizedFileURL, "\(name): panels must stay")
            XCTAssertTrue(app.ejectingVolumeIDs.isEmpty, name)
            app.errorMessage = nil
            end()
        }
    }

    func testEjectIsNotRefusedForAnOperationOnAnotherPath() async throws {
        let f = try fixture()
        let source = f.sibling.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let target = f.root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let unmounter = FakeVolumeUnmounter(result: .success(()))
        let app = model(unmounter)
        try await openPanels(app, f)
        let copy = QueuedFileOperation(kind: .copy, sources: [source], targetDirectory: target)
        app.activeMutationFootprint = copy.mutationFootprint
        defer { app.activeMutationFootprint = nil }

        await app.ejectVolume(f.volume)?.value
        try await settle(app)

        XCTAssertEqual(unmounter.callCount, 1)
        XCTAssertNil(app.errorMessage)
        XCTAssertEqual(app.leftTabs[0].directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertEqual(app.rightPanel.directory, f.sibling.standardizedFileURL)
    }
}

private func isOnMainThread() -> Bool { pthread_main_np() != 0 }

/// Records each call and, when it has no result yet, suspends it until the test releases it.
private final class FakeVolumeUnmounter: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var calls = 0
    private var mainThreadCalls = 0
    private var suspended: [CheckedContinuation<Void, Error>] = []
    private var callWaiters: [CheckedContinuation<Void, Never>] = []

    init(result: Result<Void, Error>?) { self.result = result }

    var callCount: Int { lock.withLock { calls } }
    var mainThreadCallCount: Int { lock.withLock { mainThreadCalls } }

    func unmount(_ url: URL, onMainThread: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.withLock {
                calls += 1
                if onMainThread { mainThreadCalls += 1 }
                for waiter in callWaiters { waiter.resume() }
                callWaiters = []
                if let result { continuation.resume(with: result) } else { suspended.append(continuation) }
            }
        }
    }

    func waitForCall() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock {
                if calls > 0 { continuation.resume() } else { callWaiters.append(continuation) }
            }
        }
    }

    func release(_ result: Result<Void, Error>) {
        lock.withLock {
            self.result = result
            for continuation in suspended { continuation.resume(with: result) }
            suspended = []
        }
    }
}
