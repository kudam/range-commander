import Darwin
import XCTest
@testable import RangeCommander

final class MountedVolumeTests: XCTestCase {
    @MainActor
    func testSharedStoreCoalescesOverlappingLoadsWithoutBlockingMain() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let started = expectation(description: "one shared enumeration")
        started.assertForOverFulfill = true
        let loader = LocalVolumeLoader(mounts: {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            gate.wait()
            return []
        })
        let home = URL(fileURLWithPath: "/__rc_issue110__/home", isDirectory: true)
        let store = LocalVolumeStore(loader: loader, loadPlaces: {
            LocalVolumeCatalog.places(home: home, cloud: nil, trash: nil)
        })
        let first = Task { await store.reload() }
        await fulfillment(of: [started], timeout: 1)
        let second = Task { await store.reload() }
        await Task.yield()
        let heartbeat = expectation(description: "main queue stays responsive")
        DispatchQueue.main.async { heartbeat.fulfill() }
        await fulfillment(of: [heartbeat], timeout: 0.5)
        gate.signal()
        await first.value
        await second.value
        XCTAssertEqual(store.places.map(\.url), [home])
        XCTAssertTrue(store.volumes.isEmpty)
    }

    @MainActor
    func testSharedStorePublishesExplicitAvailabilityAndRefreshReturnsToUnknown() async throws {
        let mount = MountedVolume(url: URL(fileURLWithPath: "/__rc_issue110__/share", isDirectory: true),
                                  source: "//disposable/share", isLocal: false)
        let probe = expectation(description: "only explicit navigation probes")
        probe.assertForOverFulfill = true
        let loader = LocalVolumeLoader(mounts: { [mount] }, localMetadata: { _ in
            XCTFail("Shared passive discovery must not read network metadata")
            throw FileSystemWorkError.unavailable
        }, networkProbe: { _ in
            XCTAssertFalse(Thread.isMainThread)
            probe.fulfill()
            throw FileSystemWorkError.unavailable
        })
        let store = LocalVolumeStore(loader: loader, loadPlaces: { [] })
        await store.reload()
        let volume = try XCTUnwrap(store.volumes.first)
        XCTAssertEqual(volume.availability, .unknown)
        let availability = await store.availabilityForUserNavigation(to: volume)
        XCTAssertEqual(availability, .unavailable)
        XCTAssertEqual(store.volumes.first?.availability, .unavailable)
        await store.reload()
        XCTAssertEqual(store.volumes.first?.availability, .unknown)
        await fulfillment(of: [probe], timeout: 1)
    }

    @MainActor
    func testAsyncMountedFolderGrantKeepsExactSelectionAndCancellationPolicy() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-Grant92-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try isolatedTestDefaults().defaults
        let target = root.appendingPathComponent("missing-mount")
        let store = FolderPermissionStore(defaults: defaults,
            startAccessing: { _ in XCTFail("An incorrect selection must never get a security scope"); return false },
            selectFolder: { _, _ in root }, networkLocation: { _ in true })
        let result = await store.requestAccessWithoutBlocking(for: target, requiringExactSelection: true)
        guard case .selectedFolderMustMatchTarget = result else { return XCTFail("Exact mount selection must be preserved") }
        let cancelled = FolderPermissionStore(defaults: defaults,
            selectFolder: { _, _ in nil }, networkLocation: { _ in true })
        let cancellation = await cancelled.requestAccessWithoutBlocking(for: target, requiringExactSelection: true)
        guard case .cancelled = cancellation else { return XCTFail("Permission cancellation must remain explicit") }
        XCTAssertNil(defaults.object(forKey: "RangeCommander.folderBookmarks.v1"))
    }

    @MainActor
    func testRepeatedRefreshOfOneHungMountDoesNotOccupyMoreSlots() async throws {
        let work = BoundedFileSystemWork(limit: 2)
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "one mount probe started")
        let ended = expectation(description: "original mount probe ended")
        defer { gate.signal() }
        let task = Task {
            try? await work.run(timeout: 0.05, key: "dead-mount") {
                started.fulfill()
                gate.wait()
                ended.fulfill()
                return true
            }
        }
        await fulfillment(of: [started], timeout: 1)
        _ = await task.value
        for _ in 0..<3 {
            let result = try? await work.run(timeout: 0.03, key: "dead-mount") {
                XCTFail("A refresh must not start another probe of the same blocked mount")
                return true
            }
            XCTAssertNil(result)
        }
        let other = try await work.run(key: "healthy-mount") { true }
        XCTAssertTrue(other, "An unrelated healthy mount can still use the other slot")
        gate.signal()
        await fulfillment(of: [ended], timeout: 1)
    }

    @MainActor
    func testHungProviderTimesOutWithoutBlockingMainAndKeepsWorkerLimit() async throws {
        let provider = HangingVolumes()
        let work = BoundedFileSystemWork(limit: 2)
        defer { provider.release() }
        let loader = LocalVolumeLoader(mounts: { provider.read() }, enumerationWork: work, timeout: 0.08)
        let started = Date()
        let heartbeat = expectation(description: "main queue remains responsive")
        DispatchQueue.main.async { heartbeat.fulfill() }
        async let first = loader.load()
        async let second = loader.load()
        await fulfillment(of: [heartbeat], timeout: 0.5)
        let results = await (first, second)
        XCTAssertTrue(results.0.isEmpty)
        XCTAssertTrue(results.1.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        for _ in 0..<5 { _ = await loader.load() }
        XCTAssertEqual(provider.calls, 2, "Timeout must not release a worker still inside the provider")
        provider.release()
        await fulfillment(of: [provider.finished], timeout: 1)
    }

    @MainActor
    func testUserRequestedDeadVolumeTimesOutWithoutBlockingMainAndCanRecover() async throws {
        let dead = LocalVolume(url: URL(fileURLWithPath: "/__rc_issue102__/dead", isDirectory: true),
                               name: "dead", availability: .unknown, isNetwork: true)
        let healthy = LocalVolume(url: URL(fileURLWithPath: "/__rc_issue102__/healthy", isDirectory: true),
                                  name: "healthy", availability: .unknown, isNetwork: true)
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "explicit network probe started")
        let heartbeat = expectation(description: "main queue remains responsive")
        let finished = expectation(description: "dead directory worker released")
        defer { release.signal() }
        let loader = LocalVolumeLoader(networkProbe: { url in
            XCTAssertFalse(Thread.isMainThread)
            if url == dead.url {
                started.fulfill()
                release.wait()
                finished.fulfill()
            }
        }, navigationWork: BoundedFileSystemWork(limit: 2), navigationTimeout: 0.1)
        async let deadResult = loader.availabilityForUserNavigation(to: dead)
        await fulfillment(of: [started], timeout: 1)
        DispatchQueue.main.async { heartbeat.fulfill() }
        let healthyResult = await loader.availabilityForUserNavigation(to: healthy)
        let unavailable = await deadResult
        await fulfillment(of: [heartbeat], timeout: 0.5)
        XCTAssertEqual(unavailable, .unavailable)
        XCTAssertEqual(healthyResult, .available)
        release.signal()
        await fulfillment(of: [finished], timeout: 1)
        var recoveredLoader = loader
        recoveredLoader.networkProbe = { _ in }
        let recovered = await recoveredLoader.availabilityForUserNavigation(to: dead)
        XCTAssertEqual(recovered, .available, "An explicit retry can recover")
    }

    @MainActor
    func testPassiveRefreshUsesMountNamesAndNeverReadsNetworkMetadata() async throws {
        let root = MountedVolume(url: URL(fileURLWithPath: "/", isDirectory: true), source: "/dev/disk1s1", isLocal: true)
        let network = MountedVolume(url: URL(fileURLWithPath: "/__rc_issue102__/Shared Files-1", isDirectory: true),
                                    source: "//server/Shared%20Files", isLocal: false)
        let hidden = MountedVolume(url: URL(fileURLWithPath: "/__rc_issue102__/hidden", isDirectory: true),
                                   source: "//server/hidden", isLocal: false, isHidden: true)
        let loader = LocalVolumeLoader(mounts: { [root, network, hidden] }, localMetadata: { mount in
            XCTAssertTrue(mount.isLocal, "No opendir, fileExists, or resourceValues on passive network items")
            return LocalVolumeCandidate(url: mount.url, name: "System", isLocal: true)
        }, networkProbe: { _ in
            XCTFail("Neither visible nor hidden network mounts may be probed passively")
        })
        for _ in 0..<3 {
            let volumes = await loader.load()
            XCTAssertEqual(volumes.map(\.name), ["System", "Shared Files-1"])
            let share = try XCTUnwrap(volumes.first { $0.url == network.url })
            XCTAssertEqual(share.availability, .unknown)
            XCTAssertTrue(share.canNavigate, "Unknown status must not prevent explicit opening")
            XCTAssertEqual(share.displayName, share.name)
            XCTAssertEqual(share.displaySymbol, "network")
            XCTAssertEqual(share.helpText, L10n.string("volume.unknown"))
            XCTAssertTrue(share.canEject)
            XCTAssertTrue(share.isNetwork)
        }
    }

    @MainActor
    func testExplicitProbeFailureMarksUnavailableAndPassiveRefreshAllowsRetry() async throws {
        let mount = MountedVolume(url: URL(fileURLWithPath: "/__rc_issue102__/share", isDirectory: true),
                                  source: "//server/share", isLocal: false)
        let loader = LocalVolumeLoader(mounts: { [mount] }, localMetadata: { _ in
            XCTFail("Network discovery must never fall back to file metadata")
            throw FileSystemWorkError.unavailable
        }, networkProbe: { _ in
            XCTAssertFalse(Thread.isMainThread)
            throw FileSystemWorkError.unavailable
        })
        let volumes = await loader.load()
        var share = try XCTUnwrap(volumes.first)
        share.availability = await loader.availabilityForUserNavigation(to: share)
        XCTAssertEqual(share.availability, .unavailable)
        XCTAssertTrue(share.canNavigate, "A failed or timed-out user request must still allow explicit retry")
        XCTAssertTrue(share.canEject)
        XCTAssertEqual(share.displayName, L10n.string("volume.unavailableNamed", "share"))
        XCTAssertEqual(share.displaySymbol, "exclamationmark.triangle")
        let refreshed = await loader.load()
        XCTAssertEqual(refreshed.first?.availability, .unknown)
        XCTAssertEqual(refreshed.first?.canNavigate, true)
    }

    @MainActor
    func testLocalNavigationDoesNotRunNetworkProbe() async throws {
        let volume = LocalVolume(url: URL(fileURLWithPath: "/", isDirectory: true), name: "System")
        let loader = LocalVolumeLoader(networkProbe: { _ in
            XCTFail("A local open must not probe the network")
        })
        let result = await loader.availabilityForUserNavigation(to: volume)
        XCTAssertEqual(result, .available)
    }

    @MainActor
    func testExplicitNetworkNavigationReadsOnlyDisposableRequestedDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-Open102-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("opened explicitly".utf8).write(to: root.appendingPathComponent("proof.txt"))
        let volume = LocalVolume(url: root, name: "Disposable share", availability: .unknown, isNetwork: true)
        let availability = await LocalVolumeLoader().availabilityForUserNavigation(to: volume)
        XCTAssertEqual(availability, .available)
        let panel = PanelModel(directory: root)
        try await awaitState(of: panel, description: "explicit network panel load") { !panel.isLoading }
        XCTAssertFalse(panel.isLoading)
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.entries.map(\.name), ["proof.txt"])
    }

    @MainActor
    func testRestoredHistoryAndFavoritesKeepDirectoryHintsWithoutVisitingSavedPaths() async throws {
        let defaults = try isolatedTestDefaults().defaults
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-Restore102-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let savedPath = "/__rc_issue102__/unopened-share/subfolder"
        let saved: [String: Any] = ["path": root.path, "sortKey": "name", "sortAscending": true,
                                   "backHistory": [savedPath], "forwardHistory": [savedPath + "/next"]]
        let layout: [String: Any] = ["left": [saved], "right": [saved],
                                    "leftActiveIndex": 0, "rightActiveIndex": 0, "activePanel": "left"]
        defaults.set(try JSONSerialization.data(withJSONObject: layout), forKey: "RangeCommander.tabs.v1")
        defaults.set([savedPath], forKey: "RangeCommander.favoriteFolders.v1")
        let restored = AppModel.restoredTabs(defaults: defaults, home: root, showHiddenLocalFiles: false)
        let favorites = FavoriteFolders(defaults: defaults)
        XCTAssertEqual(favorites.folders.first?.path, savedPath)
        XCTAssertEqual(favorites.folders.first?.url.hasDirectoryPath, true)
        for panel in restored.left + restored.right {
            try await awaitState(of: panel, description: "restored panel load") { !panel.isLoading }
            XCTAssertFalse(panel.isLoading)
            XCTAssertNil(panel.loadError)
            XCTAssertEqual(panel.directory, root.standardizedFileURL)
            XCTAssertEqual(panel.savedLocalBackHistory, [savedPath])
            XCTAssertEqual(panel.savedLocalForwardHistory, [savedPath + "/next"])
        }
    }

    func testSMBMountSourceMatchesHostShareAndPortWithoutRemountMetadata() throws {
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://NAS.example/Shared%20Files/photos")))
        let mount = MountedVolume(url: URL(fileURLWithPath: "/Volumes/Shared Files-1"),
                                  source: "//user@nas.example/Shared%20Files", isLocal: false)
        XCTAssertTrue(mount.matchesSMB(location))
        XCTAssertFalse(MountedVolume(url: mount.url, source: "//other/Shared%20Files", isLocal: false).matchesSMB(location))
        XCTAssertFalse(MountedVolume(url: mount.url, source: "//nas.example:1445/Shared%20Files", isLocal: false).matchesSMB(location))
        XCTAssertFalse(MountedVolume(url: mount.url, source: "//nas.example/Other", isLocal: false).matchesSMB(location))
    }

    @MainActor
    func testSMBLookupUsesOnlyInjectedMountsAndChecksMatchingHealthyRoot() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-Mount92-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://server/share/subfolder")))
        let flow = SystemSMBMountFlow(volumes: {
            XCTAssertFalse(Thread.isMainThread)
            return [MountedVolume(url: URL(fileURLWithPath: "/nonexistent-unrelated"), source: "//other/share", isLocal: false),
                    MountedVolume(url: root, source: "//user@server/share", isLocal: false)]
        })
        let result = await flow.mountedURL(for: location)
        XCTAssertEqual(result, root)
    }

    @MainActor
    func testCancellationReturnsBeforeBlockedWorkAndDiscardsLateResource() async throws {
        let work = BoundedFileSystemWork(limit: 1)
        let started = expectation(description: "worker entered")
        let discarded = expectation(description: "late resource discarded")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let task = Task {
            try await work.run(timeout: 5, discard: { value in
                XCTAssertEqual(value, 42)
                discarded.fulfill()
            }) {
                started.fulfill()
                gate.wait()
                return 42
            }
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation expected") }
        catch { XCTAssertTrue(error is CancellationError) }
        gate.signal()
        await fulfillment(of: [discarded], timeout: 1)
    }
}

private final class HangingVolumes: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let gate = DispatchSemaphore(value: 0)
    let finished: XCTestExpectation = {
        let expectation = XCTestExpectation(description: "blocked providers returned")
        expectation.expectedFulfillmentCount = 2
        return expectation
    }()

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func read() -> [MountedVolume] {
        XCTAssertFalse(Thread.isMainThread)
        lock.lock()
        count += 1
        lock.unlock()
        gate.wait()
        finished.fulfill()
        return []
    }

    func release() { gate.signal(); gate.signal() }
}
