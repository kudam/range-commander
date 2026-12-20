import Foundation
import XCTest
@testable import RangeCommander

final class SMBConnectionServiceTests: XCTestCase {
    func testParsesSMBURLWithDefaultPortAndNoCredentials() throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share/photos")!)

        XCTAssertEqual(location.scheme, .smb)
        XCTAssertEqual(location.host, "nas.example")
        XCTAssertEqual(location.port, 445)
        XCTAssertEqual(location.path, "/share/photos")
        XCTAssertEqual(location.url?.absoluteString, "smb://nas.example:445/share/photos")
        XCTAssertFalse(location.url?.absoluteString.contains("@") == true)
        XCTAssertFalse(location.url?.absoluteString.contains("secret") == true)
    }

    func testRejectsCredentialsQueryFragmentAndTraversal() {
        let inputs = [
            "smb://user:secret@nas.example/share",
            "smb://nas.example/share?password=secret",
            "smb://nas.example/share#secret",
            "smb://nas.example/share/../private"
        ]

        for input in inputs {
            XCTAssertThrowsError(try RemoteLocation(smbURL: URL(string: input)!))
        }
    }

    func testRemoteURLRejectsTraversalComponents() throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)

        XCTAssertThrowsError(try RemoteURL(location: location, path: "/../outside"))
        XCTAssertThrowsError(try RemoteURL(location: location, path: "/share/./child"))
        XCTAssertThrowsError(try RemoteURL(location: location, path: "/share/\0child"))
    }

    func testConnectAndListUseInjectedMountedRootWithoutWriteAPI() async throws {
        let root = try temporaryDirectory()
        let share = root.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false)
        FileManager.default.createFile(
            atPath: share.appendingPathComponent("readme.txt").path,
            contents: Data("read-only".utf8)
        )
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let service = SMBConnectionService(mountFlow: FixedSMBMountFlow(result: share))

        let session = try await service.connect(to: location)
        let entries = try await service.list(try RemoteURL(location: location), session: session)

        XCTAssertEqual(entries.map(\.name), ["readme.txt"])
        XCTAssertEqual(entries.first?.size, 9)
        await service.disconnect(session)
    }

    func testMissingMountIsAnExplicitError() async throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/missing-share")!)
        let service = SMBConnectionService(mountFlow: FixedSMBMountFlow(result: nil))
        let session = try await service.connect(to: location)

        do {
            _ = try await service.list(try RemoteURL(location: location), session: session)
            XCTFail("Listing an unmounted share must fail explicitly")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .notMounted)
        }
    }

    func testMountFailureDoesNotProduceAConnectedSession() async throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let service = SMBConnectionService(mountFlow: FailingSMBMountFlow())

        do {
            _ = try await service.connect(to: location)
            XCTFail("A failed native mount must not be reported as connected")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .systemFlowFailed)
        }
    }

    func testNativeMountTimeoutAndFailureSelectVerifiedSystemUIFallback() {
        XCTAssertTrue(SMBMountFallbackPolicy.shouldUseSystemUI(after: SMBConnectionError.timedOut))
        XCTAssertTrue(SMBMountFallbackPolicy.shouldUseSystemUI(after: SMBConnectionError.systemFlowFailed))
        XCTAssertTrue(SMBMountFallbackPolicy.shouldUseSystemUI(after: SMBConnectionError.systemMountPermissionDenied))
        XCTAssertFalse(SMBMountFallbackPolicy.shouldUseSystemUI(after: SMBConnectionError.cancelled))
        XCTAssertFalse(SMBMountFallbackPolicy.shouldUseSystemUI(after: CancellationError()))
        XCTAssertFalse(SMBMountFallbackPolicy.shouldUseSystemUI(after: SMBConnectionError.invalidLocation))
    }

    func testListingRejectsSymlinkThatEscapesMountedRoot() async throws {
        let root = try temporaryDirectory()
        let outside = root.deletingLastPathComponent().appendingPathComponent("RangeCommanderSMB-outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let service = SMBConnectionService(mountFlow: FixedSMBMountFlow(result: root))
        let session = try await service.connect(to: location)

        do {
            _ = try await service.list(try RemoteURL(location: location, path: "/link"), session: session)
            XCTFail("A path resolving outside the mount root must be rejected")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .pathEscapesMount)
        }
    }

    func testConnectTimeoutAndCancellationAreReported() async throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let timeoutService = SMBConnectionService(
            options: SMBConnectionOptions(timeout: .milliseconds(20)),
            mountFlow: SlowSMBMountFlow()
        )

        do {
            _ = try await timeoutService.connect(to: location)
            XCTFail("A blocked system flow must time out")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .timedOut)
        }

        let cancellationService = SMBConnectionService(
            options: SMBConnectionOptions(timeout: .seconds(10)),
            mountFlow: SlowSMBMountFlow()
        )
        let task = Task { try await cancellationService.connect(to: location) }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled SMB flow must not succeed")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testSystemFallbackTimeoutThrowsTimedOutInsteadOfNilMountURL() async throws {
        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let flow = SystemSMBMountFlow(
            volumes: { [] },
            nativeMountTimeout: .milliseconds(20),
            systemMountPollAttempts: 2,
            systemMountPollInterval: .milliseconds(1),
            openSystemURL: { _ in true },
            nativeMount: { _, _ in throw SMBConnectionError.timedOut }
        )
        let service = SMBConnectionService(options: SMBConnectionOptions(timeout: .seconds(5)), mountFlow: flow)

        do {
            _ = try await service.connect(to: location)
            XCTFail("Timed out system fallback must throw SMBConnectionError.timedOut instead of returning mountURL: nil")
        } catch let error as SMBConnectionError {
            XCTAssertEqual(error, .timedOut)
        }
    }

    @MainActor
    func testAppModelSurfacesUserFacingErrorWhenSMBMountTimesOut() async throws {
        let defaults = try isolatedTestDefaults().defaults
        let flow = SystemSMBMountFlow(
            volumes: { [] },
            nativeMountTimeout: .milliseconds(20),
            systemMountPollAttempts: 2,
            systemMountPollInterval: .milliseconds(1),
            openSystemURL: { _ in true },
            nativeMount: { _, _ in throw SMBConnectionError.timedOut }
        )
        let model = AppModel(
            previewService: InertPreviewService(),
            smbService: SMBConnectionService(options: SMBConnectionOptions(timeout: .seconds(5)), mountFlow: flow),
            userDefaults: defaults
        )
        let originalTabID = model.active.id

        model.connectSMB(address: "smb://nas.example/share")
        try await awaitState(of: model, description: "SMB mount timeout surfaced") {
            !model.smbIsConnecting && model.smbStatusMessage != nil
        }

        XCTAssertEqual(model.smbStatusMessage, SMBConnectionError.timedOut.localizedDescription)
        XCTAssertFalse(model.smbStatusMessage?.isEmpty ?? true)
        XCTAssertNil(model.pendingSMBSession)
        XCTAssertEqual(model.tabs(for: .left).map(\.id), [originalTabID])
    }

    func testListRespectsShowHiddenParameter() async throws {
        let root = try temporaryDirectory()
        let share = root.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: share.appendingPathComponent("visible.txt").path, contents: Data("a".utf8))
        FileManager.default.createFile(atPath: share.appendingPathComponent(".dot-hidden").path, contents: Data("b".utf8))
        let flaggedURL = share.appendingPathComponent("finder-hidden.txt")
        FileManager.default.createFile(atPath: flaggedURL.path, contents: Data("c".utf8))
        var resourceValues = URLResourceValues()
        resourceValues.isHidden = true
        var mutableFlaggedURL = flaggedURL
        try mutableFlaggedURL.setResourceValues(resourceValues)

        let location = try RemoteLocation(smbURL: URL(string: "smb://nas.example/share")!)
        let service = SMBConnectionService(mountFlow: FixedSMBMountFlow(result: share))
        let session = try await service.connect(to: location)
        let directory = try RemoteURL(location: location)

        let defaultEntries = try await service.list(directory, session: session)
        XCTAssertEqual(defaultEntries.map(\.name), ["visible.txt"])

        let hiddenExcluded = try await service.list(directory, session: session, showHidden: false)
        XCTAssertEqual(hiddenExcluded.map(\.name), ["visible.txt"])

        let hiddenIncluded = try await service.list(directory, session: session, showHidden: true)
        XCTAssertEqual(Set(hiddenIncluded.map(\.name)), ["visible.txt", ".dot-hidden", "finder-hidden.txt"])
    }

    @MainActor
    func testMountedSMBTabRespectsShowHiddenPreferenceToggle() async throws {
        let mount = try temporaryDirectory()
        FileManager.default.createFile(atPath: mount.appendingPathComponent("visible.txt").path, contents: Data("v".utf8))
        FileManager.default.createFile(atPath: mount.appendingPathComponent(".smb-hidden").path, contents: Data("h".utf8))
        let defaults = try isolatedTestDefaults().defaults

        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: defaults,
            folderAccessRequester: { _, _, _ in .alreadyGranted }
        )
        let origin = model.activePanel(for: .left)
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        try await model.finishSMBConnection(
            for: .left,
            targetTabID: origin.id,
            session: SMBRemoteSession(location: location, mountURL: mount)
        )
        let smbTab = model.activePanel(for: .left)
        try await awaitState(of: smbTab, description: "SMB tab initial load") { !smbTab.isLoading }
        XCTAssertEqual(smbTab.entries.map(\.name), ["visible.txt"])

        model.setShowHiddenLocalFiles(true)
        try await awaitState(of: smbTab, description: "SMB tab reload with hidden files shown") {
            !smbTab.isLoading && smbTab.entries.contains { $0.name == ".smb-hidden" }
        }
        XCTAssertEqual(Set(smbTab.entries.map(\.name)), ["visible.txt", ".smb-hidden"])

        model.setShowHiddenLocalFiles(false)
        try await awaitState(of: smbTab, description: "SMB tab reload with hidden files hidden") {
            !smbTab.isLoading && !smbTab.entries.contains { $0.name == ".smb-hidden" }
        }
        XCTAssertEqual(smbTab.entries.map(\.name), ["visible.txt"])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderSMB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private struct FixedSMBMountFlow: SMBSystemMountFlow {
    let result: URL?

    func mount(location: RemoteLocation) async throws -> URL? {
        _ = location
        return result
    }
}

private struct SlowSMBMountFlow: SMBSystemMountFlow {
    func mount(location: RemoteLocation) async throws -> URL? {
        _ = location
        try await Task.sleep(for: .seconds(3600))
        return nil
    }
}

private struct FailingSMBMountFlow: SMBSystemMountFlow {
    func mount(location: RemoteLocation) async throws -> URL? {
        _ = location
        throw SMBConnectionError.systemFlowFailed
    }
}

actor GatedSMBMountFlow: SMBSystemMountFlow {
    let result: URL
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(result: URL) {
        self.result = result
    }

    func mount(location: RemoteLocation) async throws -> URL? {
        _ = location
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        if !released {
            await withCheckedContinuation { continuation in
                if released { continuation.resume(); return }
                releaseContinuation = continuation
            }
        }
        return result
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            if started { continuation.resume(); return }
            startWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
