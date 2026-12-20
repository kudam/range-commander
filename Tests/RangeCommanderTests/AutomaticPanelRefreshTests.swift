import os
import XCTest
@testable import RangeCommander

@MainActor
final class AutomaticPanelRefreshTests: XCTestCase {
    func testRefreshPolicyRejectsStaleAndInvisibleResults() {
        let a = URL(fileURLWithPath: "/a")
        let b = URL(fileURLWithPath: "/b")
        func allowed(_ observing: Bool = true, _ loading: Bool = false, _ local: Bool = true,
                     _ current: URL? = nil, _ generation: Int = 3) -> Bool {
            DirectoryRefreshPolicy.mayApply(observing: observing, loading: loading, localListing: local,
                requestedDirectory: a, currentDirectory: current ?? a,
                requestedGeneration: 3, currentGeneration: generation)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(false))
        XCTAssertFalse(allowed(true, true))
        XCTAssertFalse(allowed(true, false, false))
        XCTAssertFalse(allowed(true, false, true, b))
        XCTAssertFalse(allowed(true, false, true, a, 4))
    }

    func testExternalChangesPreserveSelectionAndFilter() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("keep.txt")
        let removed = folder.appendingPathComponent("removed.txt")
        try Data("kept".utf8).write(to: kept)
        try Data().write(to: removed)
        let panel = PanelModel(directory: folder)
        try await wait { !panel.isLoading }
        panel.selection = [kept.path]
        panel.openQuickSearch()
        panel.quickSearchQuery = "keep"
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        try await waitUntil("directory observation installation") { panel.isObservingDirectory }

        try FileManager.default.removeItem(at: removed)
        let added = folder.appendingPathComponent("keep-new.txt")
        try Data("new".utf8).write(to: added)
        try await wait { panel.entries.contains { $0.id == added.path } && !panel.entries.contains { $0.id == removed.path } }
        XCTAssertEqual(panel.selection, [kept.path])
        XCTAssertEqual(panel.quickSearchQuery, "keep")
        XCTAssertEqual(Set(panel.visibleEntries.map(\.id)), [kept.path, added.path])
    }

    func testBurstIsCoalescedIntoOnePanelUpdate() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let panel = PanelModel(directory: folder)
        try await wait { !panel.isLoading }
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        try await waitUntil("directory observation installation") { panel.isObservingDirectory }
        var updates = 0
        let duplicateUpdate = expectation(description: "no duplicate panel publication after the burst")
        duplicateUpdate.isInverted = true
        let stopObserving = observeTrackedChanges(of: { _ = panel.entries }) {
            updates += 1
            if updates > 1 { duplicateUpdate.fulfill() }
        }
        defer { stopObserving() }
        for index in 0..<100 {
            try Data().write(to: folder.appendingPathComponent("item-\(index)"))
        }
        try await wait { panel.entries.count == 100 }
        await fulfillment(of: [duplicateUpdate], timeout: 0.4)
        XCTAssertEqual(updates, 1)
    }

    func testStoppingObservationIgnoresLaterChanges() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let panel = PanelModel(directory: folder)
        try await wait { !panel.isLoading }
        panel.startObservingDirectory()
        panel.stopObservingDirectory()
        let unexpectedUpdate = expectation(description: "stopped observation must not publish later changes")
        unexpectedUpdate.isInverted = true
        let stopObserving = observeTrackedChanges(of: { _ = panel.entries }) { unexpectedUpdate.fulfill() }
        defer { stopObserving() }
        try Data().write(to: folder.appendingPathComponent("later"))
        await fulfillment(of: [unexpectedUpdate], timeout: 0.6)
        XCTAssertTrue(panel.entries.isEmpty)
    }

    func testExtendedColumnsKeepMetadataAfterSortingAndAutomaticRefresh() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("keep.txt")
        try Data("kept".utf8).write(to: file)
        let panel = PanelModel(directory: folder)
        try await wait { !panel.isLoading }
        XCTAssertNil(panel.entries.first?.permissions)
        panel.selection = [file.path]
        panel.quickSearchQuery = "keep"
        panel.setShowsExtendedFileMetadata(true)
        try await wait { !panel.isLoading }
        XCTAssertNotNil(panel.entries.first?.permissions)
        panel.setSortOrder(for: .permissions, ascending: false)
        try await wait { !panel.isLoading }
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        let added = folder.appendingPathComponent("keep-new.bin")
        try Data("new".utf8).write(to: added)
        panel.refreshAutomatically()
        try await wait { panel.entries.count == 2 }
        XCTAssertTrue(panel.entries.allSatisfy { $0.permissions != nil && $0.created != nil })
        XCTAssertEqual(panel.selection, [file.path])
        XCTAssertEqual(panel.quickSearchQuery, "keep")
        XCTAssertEqual(panel.sortOrder, .init(key: .permissions, ascending: false))
    }

    func testListingFinishedAfterTimeoutFillsCurrentFolder() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = SnapshotPreparationGate()
        defer { gate.release() }
        let panel = PanelModel(directory: folder, reader: DirectoryReader { _ in gate.prepare() }, listingTimeout: 0.1)
        try await wait { !panel.isLoading }
        XCTAssertEqual(panel.loadError, FileSystemWorkError.unavailable.localizedDescription)
        XCTAssertTrue(panel.entries.isEmpty)

        gate.release()

        try await wait { panel.entries.map(\.name) == ["document.txt"] }
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.directory, folder)
    }

    func testBlockedObservationStartsAfterAutomaticRefreshRecoversListing() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let listingGate = SnapshotPreparationGate()
        let observerGate = SnapshotPreparationGate()
        defer { listingGate.release(); observerGate.release() }
        let panel = PanelModel(
            directory: folder, reader: DirectoryReader { _ in listingGate.prepare() }, listingTimeout: 0.1,
            directoryObserver: DirectoryChangeObserver { observerGate.prepare(); return open($0.path, O_EVTONLY) }
        )
        try await wait { !panel.isLoading }
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        // The refresh clears the timeout error before the blocked listing finishes.
        try await wait { panel.entries.map(\.name) == ["document.txt"] && panel.loadError == nil }
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertFalse(panel.isObservingDirectory)
        try Data().write(to: folder.appendingPathComponent("missed.txt"))

        listingGate.release()
        observerGate.release()

        try await waitUntil("late directory observation") { panel.isObservingDirectory }
        try await waitUntil("change made before observation started") {
            Set(panel.entries.map(\.name)) == ["document.txt", "missed.txt"]
        }
        try Data().write(to: folder.appendingPathComponent("observed.txt"))
        try await wait { panel.entries.contains { $0.name == "observed.txt" } }
    }

    func testListingFinishedAfterTimeoutDoesNotCancelNewerRefresh() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let listingGate = SnapshotPreparationGate()
        let refreshGate = SnapshotPreparationGate()
        defer { listingGate.release(); refreshGate.release() }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let reader = DirectoryReader { _ in
            let read = reads.withLock { $0 += 1; return $0 }
            if read == 1 { listingGate.prepare() } else { refreshGate.prepare() }
        }
        // Without change events, only the refresh already running can see the new file.
        let panel = PanelModel(directory: folder, reader: reader, listingTimeout: 2,
                               directoryObserver: DirectoryChangeObserver { _ in -1 })
        try await wait { !panel.isLoading }
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        let refreshStarted = await refreshGate.waitUntilStarted()
        XCTAssertTrue(refreshStarted)

        listingGate.release()
        try await wait { panel.entries.map(\.name) == ["document.txt"] }
        try Data().write(to: folder.appendingPathComponent("new.txt"))
        refreshGate.release()

        try await waitUntil("newer refresh") { Set(panel.entries.map(\.name)) == ["document.txt", "new.txt"] }
    }

    func testAutomaticRefreshClearsListingTimeoutError() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = SnapshotPreparationGate()
        defer { gate.release() }
        let panel = PanelModel(directory: folder, reader: DirectoryReader { _ in gate.prepare() }, listingTimeout: 0.1)
        try await wait { !panel.isLoading }
        XCTAssertNotNil(panel.loadError)

        // The first listing stays blocked; only the automatic refresh can succeed.
        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }

        try await wait { panel.entries.map(\.name) == ["document.txt"] }
        XCTAssertNil(panel.loadError)
    }

    func testAutomaticRefreshKeepsErrorFromFailedNavigation() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let gate = SnapshotPreparationGate()
        defer { gate.release() }
        let panel = PanelModel(directory: folder, reader: DirectoryReader { if $0.path == other.path { gate.prepare() } },
                               listingTimeout: 0.5)
        try await wait { !panel.isLoading && panel.entries.count == 2 }
        panel.navigate(to: other)
        try await wait { !panel.isLoading }
        XCTAssertEqual(panel.directory, folder)
        let error = try XCTUnwrap(panel.loadError)

        panel.startObservingDirectory()
        defer { panel.stopObservingDirectory() }
        try Data().write(to: folder.appendingPathComponent("new.txt"))
        panel.refreshAutomatically()

        try await wait { panel.entries.count == 3 }
        XCTAssertEqual(panel.loadError, error, "The error belongs to the other folder")
    }

    func testListingFinishedAfterTimeoutNeverChangesFolder() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try Data().write(to: other.appendingPathComponent("late.txt"))
        let gate = SnapshotPreparationGate()
        defer { gate.release() }
        let panel = PanelModel(directory: folder, reader: DirectoryReader { if $0.path == other.path { gate.prepare() } },
                               listingTimeout: 0.5)
        try await wait { !panel.isLoading && panel.entries.count == 2 }
        panel.navigate(to: other)
        try await wait { !panel.isLoading }
        let error = try XCTUnwrap(panel.loadError)

        gate.release()
        let finished = await gate.waitUntilFinished()
        XCTAssertTrue(finished)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(panel.directory, folder)
        XCTAssertEqual(Set(panel.entries.map(\.name)), ["document.txt", "other"])
        XCTAssertEqual(panel.loadError, error)
    }

    func testListingFinishedAfterTimeoutDoesNotReplaceNewerListing() async throws {
        let folder = try makeFolder(containing: "document.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = SnapshotPreparationGate()
        defer { gate.release() }
        let panel = PanelModel(directory: folder, reader: DirectoryReader { _ in gate.prepare() }, listingTimeout: 0.5)
        try await wait { !panel.isLoading }
        XCTAssertNotNil(panel.loadError)
        panel.load()
        try await wait { !panel.isLoading && panel.loadError == nil }
        XCTAssertEqual(panel.entries.map(\.name), ["document.txt"])

        // Only the late listing can see this file; nothing observes the folder.
        try Data().write(to: folder.appendingPathComponent("late.txt"))
        gate.release()
        let finished = await gate.waitUntilFinished()
        XCTAssertTrue(finished)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(panel.entries.map(\.name), ["document.txt"])
    }

    private func makeFolder(containing name: String?) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let name { try Data().write(to: folder.appendingPathComponent(name)) }
        return folder
    }

    private func wait(_ predicate: () -> Bool) async throws {
        try await waitUntil("panel update", predicate)
    }
}
