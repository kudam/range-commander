import AppKit
import CryptoKit
import Foundation
import os
import XCTest
@testable import RangeCommander

/// #224: Opening an archive inside an archive (nested archive navigation, private temp copy,
/// depth limit, cancellation, cleanup on leave/tab-close/quit, session restore, F3/F5/Extract).
@MainActor
final class NestedArchiveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("NestedArchiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Helpers

    private func isolatedDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        return defaults
    }

    private func makeModel(
        leftDir: URL,
        rightDir: URL,
        tempRoot: URL,
        defaults: UserDefaults? = nil
    ) async throws -> AppModel {
        let usedDefaults = defaults ?? isolatedDefaults()
        let model = AppModel(
            previewService: InertPreviewService(),
            archiveService: SystemArchiveService(),
            userDefaults: usedDefaults,
            fileOperationCalls: isolatedTrashCalls()
        )
        model.nestedArchiveDirectory = tempRoot
        model.leftPanel.nestedArchiveDirectory = tempRoot
        model.rightPanel.nestedArchiveDirectory = tempRoot
        model.leftPanel.navigate(to: leftDir)
        model.rightPanel.navigate(to: rightDir)
        try await waitUntil("left panel loaded") {
            !model.leftPanel.isLoading && model.leftPanel.directory == leftDir.standardizedFileURL
        }
        try await waitUntil("right panel loaded") {
            !model.rightPanel.isLoading && model.rightPanel.directory == rightDir.standardizedFileURL
        }
        return model
    }

    private func makeDirectories() throws -> (left: URL, right: URL, tempRoot: URL) {
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let tempRoot = root.appendingPathComponent("nested-temp", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        return (left.standardizedFileURL, right.standardizedFileURL, tempRoot.standardizedFileURL)
    }

    private func makeArchive(
        in folder: URL,
        named name: String,
        format: ArchiveFormat,
        files: [String: Data]
    ) async throws -> URL {
        let staging = root.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        var sources: [URL] = []
        for (relativePath, data) in files.sorted(by: { $0.key < $1.key }) {
            let fileURL = staging.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
            let top = staging.appendingPathComponent(String(relativePath.split(separator: "/")[0]))
            if !sources.contains(top) { sources.append(top) }
        }
        let destination = folder.appendingPathComponent(name)
        _ = try await SystemArchiveService().createArchive(sources, format: format, destination: destination)
        return destination
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 15,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for \(description)")
                throw NSError(domain: "NestedArchiveTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(description)"])
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForPanelArchiveNavigation(_ panel: PanelModel) async throws {
        try await waitUntil("panel archive navigation") {
            !panel.isLoading && !panel.isExtractingNestedArchive && panel.archiveBrowser?.isLoading != true
        }
    }

    private func selectArchiveItem(named name: String, in panel: PanelModel) throws -> ArchiveItem {
        let browser = try XCTUnwrap(panel.archiveBrowser)
        let item = try XCTUnwrap(browser.visibleItems.first(where: { $0.name == name }), "Missing archive item \(name)")
        panel.archiveSelection = [item.path]
        return item
    }

    private func tempContents(in tempRoot: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: tempRoot.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
    }

    private func enterOuterArchive(_ url: URL, in model: AppModel) async throws {
        let panel = model.leftPanel
        panel.load()
        try await waitForPanelArchiveNavigation(panel)
        let entry = try XCTUnwrap(panel.entries.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }))
        panel.selection = [entry.id]
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertTrue(panel.isBrowsingArchive)
        XCTAssertNil(panel.loadError)
    }

    // MARK: - Required Tests

    func testZIPInZIPOpensAsArchivePanelShowsChainAndCleansUpOnGoParent() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["deep/hello.txt": Data("hello from inner zip".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["sub/inner.zip": innerBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)

        // Enter `sub` inside outer.zip
        _ = try selectArchiveItem(named: "sub", in: panel)
        model.openSelection()
        XCTAssertEqual(panel.pathText, outer.path + "/sub")

        // Enter `inner.zip` via the user path (Enter -> openSelection -> openArchiveSelection)
        _ = try selectArchiveItem(named: "inner.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)

        XCTAssertNil(panel.loadError)
        XCTAssertTrue(model.viewers.isEmpty, "Enter on inner.zip must open it as an archive panel, not the viewer")
        XCTAssertEqual(panel.pathText, outer.path + "/sub/inner.zip")
        XCTAssertEqual(panel.archiveBreadcrumbs.suffix(3).map(\.title), ["outer.zip", "sub", "inner.zip"])
        XCTAssertFalse(panel.pathText.contains(tempRoot.path))
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1, "Private UUID folder must hold the extracted inner archive")

        // Enter `deep` inside inner.zip
        _ = try selectArchiveItem(named: "deep", in: panel)
        model.openSelection()
        XCTAssertEqual(panel.pathText, outer.path + "/sub/inner.zip/deep")
        XCTAssertEqual(panel.archiveBreadcrumbs.suffix(4).map(\.title), ["outer.zip", "sub", "inner.zip", "deep"])
        XCTAssertEqual(panel.archiveBrowser?.items.map(\.name), ["hello.txt"])

        // First goParent stays inside inner.zip at its root
        panel.goParent()
        XCTAssertEqual(panel.pathText, outer.path + "/sub/inner.zip")
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1)

        // Second goParent returns to outer.zip/sub with inner.zip selected and deletes temp copy
        panel.goParent()
        XCTAssertEqual(panel.pathText, outer.path + "/sub")
        XCTAssertEqual(
            panel.archiveBrowser?.items.filter { panel.archiveSelection.contains($0.path) }.map(\.name),
            ["inner.zip"]
        )
        XCTAssertEqual(try tempContents(in: tempRoot), [], "UUID folder and temp copy must be gone after leaving inner archive")
        XCTAssertFalse(panel.canGoForward, "Forward history must not keep a dead entry pointing into the removed copy")

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    /// #242: the tab carries the name of the innermost archive shown and the folder again outside it.
    func testTabTitleFollowsInnermostArchiveAndReturnsToFolder() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["deep/hello.txt": Data("hello".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["sub/inner.zip": innerBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        XCTAssertEqual(panel.tabTitle, "left")

        try await enterOuterArchive(outer, in: model)
        XCTAssertEqual(panel.tabTitle, "outer.zip")
        _ = try selectArchiveItem(named: "sub", in: panel)
        model.openSelection()
        XCTAssertEqual(panel.tabTitle, "outer.zip", "A folder inside the archive keeps the archive's name")

        _ = try selectArchiveItem(named: "inner.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.archiveDepth, 2)
        XCTAssertEqual(panel.tabTitle, "inner.zip", "A nested archive shows the innermost name, not its temporary copy")
        XCTAssertFalse(panel.tabTitle.contains(tempRoot.lastPathComponent))

        panel.goParent()
        XCTAssertEqual(panel.archiveDepth, 1)
        XCTAssertEqual(panel.tabTitle, "outer.zip")

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertFalse(panel.isBrowsingArchive)
        XCTAssertEqual(panel.tabTitle, "left")
    }

    /// #242: in an archive the F5 help describes extracting the selection, as its confirmation does.
    func testF5HelpDescribesExtractionInArchiveAndCopyOutside() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["doc.txt": Data("doc".utf8)]
        )
        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        let entry = try XCTUnwrap(panel.entries.first(where: { $0.url.standardizedFileURL == outer.standardizedFileURL }))
        panel.selection = [entry.id]
        XCTAssertTrue(model.canPerformFileCommand(.copy))
        XCTAssertEqual(model.functionBarHelp(.copy), L10n.string(AppShortcuts.Command.copy.titleKey))

        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "doc.txt", in: panel)
        XCTAssertTrue(model.canPerformFileCommand(.copy))
        XCTAssertEqual(model.functionBarHelp(.copy), L10n.string("archive.selected.help"))
        XCTAssertNotEqual(L10n.string("archive.selected.help"), L10n.string(AppShortcuts.Command.copy.titleKey))

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    func testTarGzInZIPOpensAndCleansUp() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "bundle.tar.gz", format: .tarGz,
            files: ["notes/readme.txt": Data("inside tar.gz".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["bundle.tar.gz": innerBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)

        _ = try selectArchiveItem(named: "bundle.tar.gz", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)

        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.pathText, outer.path + "/bundle.tar.gz")
        XCTAssertEqual(panel.archiveBrowser?.items.map(\.name), ["notes"])
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1)

        panel.goParent()
        XCTAssertEqual(panel.pathText, outer.path)
        XCTAssertEqual(
            panel.archiveBrowser?.items.filter { panel.archiveSelection.contains($0.path) }.map(\.name),
            ["bundle.tar.gz"]
        )
        XCTAssertEqual(try tempContents(in: tempRoot), [])

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    func testThreeLevelsAndDepthLimitMessage() async throws {
        XCTAssertEqual(PanelModel.defaultMaxArchiveDepth, 5, "Production nesting depth limit must be 5")

        let (left, right, tempRoot) = try makeDirectories()
        let level4Bytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "level4.zip", format: .zip,
            files: ["leaf.txt": Data("too deep".utf8)]
        ))
        let level3Bytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "level3.zip", format: .zip,
            files: ["level4.zip": level4Bytes]
        ))
        let level2Bytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "level2.tar", format: .tar,
            files: ["level3.zip": level3Bytes]
        ))
        let level1 = try await makeArchive(
            in: left, named: "level1.zip", format: .zip,
            files: ["level2.tar": level2Bytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        panel.maxArchiveDepth = 3
        try await enterOuterArchive(level1, in: model)

        // Level 2: level2.tar
        _ = try selectArchiveItem(named: "level2.tar", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.pathText, level1.path + "/level2.tar")

        // Level 3: level3.zip
        _ = try selectArchiveItem(named: "level3.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.pathText, level1.path + "/level2.tar/level3.zip")
        XCTAssertEqual(try tempContents(in: tempRoot).count, 2)

        // Level 4 exceeds injected limit 3 -> clear localized error, no 3rd temp copy
        _ = try selectArchiveItem(named: "level4.zip", in: panel)
        model.openSelection()
        XCTAssertEqual(panel.pathText, level1.path + "/level2.tar/level3.zip")
        XCTAssertEqual(panel.loadError, L10n.string("archive.nested.depthLimit", Int64(3)))
        XCTAssertEqual(try tempContents(in: tempRoot).count, 2)

        // Leaving cleans up all nested copies
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(try tempContents(in: tempRoot), [])
    }

    func testCancelDuringInnerExtractionKeepsOuterArchiveAndLeavesNothingOnDisk() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "slow.zip", format: .zip,
            files: ["payload.bin": Data(repeating: 0x5A, count: 256 * 1024)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["slow.zip": innerBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)

        let extractionStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        final class GateState: @unchecked Sendable {
            private let lock = NSLock()
            private var pausedOnce = false
            func claimFirstChunk() -> Bool {
                lock.withLock {
                    guard !pausedOnce else { return false }
                    pausedOnce = true
                    return true
                }
            }
        }
        let gateState = GateState()
        panel.nestedArchiveMemberExtractor = { archiveURL, memberPath, expectedIdentity, cachedIndex, directory, cancellation, progress in
            try ArchiveIndex.extractMemberForViewer(
                archiveURL: archiveURL,
                memberPath: memberPath,
                expectedIdentity: expectedIdentity,
                cachedIndex: cachedIndex,
                into: directory,
                cancellation: cancellation,
                progress: { bytes in
                    progress?(bytes)
                    if gateState.claimFirstChunk() {
                        extractionStarted.signal()
                        _ = allowFinish.wait(timeout: .now() + 10)
                    }
                }
            )
        }

        _ = try selectArchiveItem(named: "slow.zip", in: panel)
        model.openSelection()

        // Wait deterministically until the real extractor wrote its first chunk into the UUID folder.
        let started: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: extractionStarted.wait(timeout: .now() + 10) == .success)
            }
        }
        XCTAssertTrue(started, "Nested archive extraction must start")
        XCTAssertTrue(panel.isExtractingNestedArchive)
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1)

        // Cancel via leaveArchive during inner extraction
        panel.leaveArchive()
        allowFinish.signal()

        try await waitForPanelArchiveNavigation(panel)
        try await waitUntil("temp folder removed after cancel") {
            (try? self.tempContents(in: tempRoot).isEmpty) == true
        }

        XCTAssertTrue(panel.isBrowsingArchive, "Cancelling inner extraction must keep the outer archive open")
        XCTAssertEqual(panel.pathText, outer.path)
        XCTAssertNil(panel.loadError, "Cancelling must not show an error")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try tempContents(in: tempRoot), [])

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    func testCleanupOnTabCloseAndQuit() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["a.txt": Data("alpha".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["inner.zip": innerBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)

        // Part A: Tab close removes the nested copy on disk
        model.createTab(in: .left)
        let secondTab = model.leftPanel
        secondTab.nestedArchiveDirectory = tempRoot
        try await waitForPanelArchiveNavigation(secondTab)
        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "inner.zip", in: secondTab)
        model.openSelection()
        try await waitForPanelArchiveNavigation(secondTab)
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1)

        XCTAssertTrue(model.closeTab(secondTab, in: .left))
        XCTAssertEqual(try tempContents(in: tempRoot), [], "Closing a tab must delete its nested archive temp copy")

        // Part B: Quit cleanup hook removes the nested copy on disk
        let activeTab = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "inner.zip", in: activeTab)
        model.openSelection()
        try await waitForPanelArchiveNavigation(activeTab)
        XCTAssertEqual(try tempContents(in: tempRoot).count, 1)

        let quitDelegate = AppQuitDelegate()
        quitDelegate.model = model
        quitDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(try tempContents(in: tempRoot), [], "Quit cleanup must delete every nested archive temp copy")
    }

    func testRestoredTabOpensAtOuterArchiveFolderWithoutTempPathOrError() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["doc.txt": Data("restored".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["inner.zip": innerBytes]
        )

        let defaults = isolatedDefaults()
        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot, defaults: defaults)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "inner.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.pathText, outer.path + "/inner.zip")

        model.persistPanelSession()
        let rawData = try XCTUnwrap(defaults.data(forKey: "RangeCommander.tabs.v1"))
        let rawJSON = try XCTUnwrap(String(data: rawData, encoding: .utf8))
        XCTAssertFalse(rawJSON.contains(tempRoot.path), "Persisted session must never store a temp path")
        XCTAssertFalse(rawJSON.contains("RangeCommander-NestedArchive"))

        // Clean up first model's temp copy before testing restore
        model.discardNestedArchiveFiles()
        XCTAssertEqual(try tempContents(in: tempRoot), [])

        let restored = AppModel(
            previewService: InertPreviewService(),
            archiveService: SystemArchiveService(),
            userDefaults: defaults,
            fileOperationCalls: isolatedTrashCalls()
        )
        restored.nestedArchiveDirectory = tempRoot
        try await waitForPanelArchiveNavigation(restored.leftPanel)

        XCTAssertEqual(restored.leftPanel.directory, left.standardizedFileURL)
        XCTAssertFalse(restored.leftPanel.isBrowsingArchive, "Restored tab must not extract at startup")
        XCTAssertEqual(restored.leftPanel.tabTitle, "left", "A restored tab is titled by its folder, not by an archive")
        XCTAssertNil(restored.leftPanel.loadError)
        XCTAssertNil(restored.errorMessage)
        XCTAssertEqual(try tempContents(in: tempRoot), [], "Startup restore must not extract nested archives")
    }

    func testDocumentInsideZIPOpensInViewerNotAsArchive() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        // A .docx is itself a valid ZIP archive, but must NOT be opened as an archive panel (#180).
        let docxBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "report.docx", format: .zip,
            files: ["word/document.xml": Data("<doc/>".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["report.docx": docxBytes]
        )

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)

        _ = try selectArchiveItem(named: "report.docx", in: panel)
        model.openSelection()
        let viewer = try XCTUnwrap(model.viewers.last, "Enter on report.docx must keep opening the viewer")
        try await waitUntil("docx viewer loaded") {
            if case .loading = viewer.state { return false }
            return true
        }

        XCTAssertEqual(panel.pathText, outer.path, "Panel must stay in outer.zip")
        XCTAssertEqual(viewer.entry.name, "report.docx")
        XCTAssertEqual(try tempContents(in: tempRoot), [], "Non-browsable document must not create a nested temp copy")

        model.closeViewer(id: viewer.id)
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    func testF3ViewerInsideNestedArchive() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["sub/note.txt": Data("nested viewer text".utf8)]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["inner.zip": innerBytes]
        )

        try setQuarantine(testQuarantineValue, at: outer)
        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "inner.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)

        _ = try selectArchiveItem(named: "sub", in: panel)
        model.openSelection()
        _ = try selectArchiveItem(named: "note.txt", in: panel)
        model.previewSelection()

        let viewer = try XCTUnwrap(model.viewers.last)
        try await waitUntil("nested F3 viewer loaded") {
            if case .loading = viewer.state { return false }
            return true
        }
        guard case .text(let text) = viewer.state else {
            return XCTFail("Expected text viewer state, got \(viewer.state)")
        }
        XCTAssertEqual(text.value, "nested viewer text")
        XCTAssertEqual(viewer.entry.url.path, outer.path + "/inner.zip/sub/note.txt")

        model.closeViewer(id: viewer.id)
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(try tempContents(in: tempRoot), [])
    }

    func testF5CopyFromNestedArchiveToLocalFolder() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let expectedDigest = SHA256.hash(data: payload)
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["payload.bin": payload]
        ))
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["inner.zip": innerBytes]
        )

        let originalPrompt = AppModel.runPrompt
        AppModel.runPrompt = { _ in .alertFirstButtonReturn }
        defer { AppModel.runPrompt = originalPrompt }

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        _ = try selectArchiveItem(named: "inner.zip", in: panel)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)

        _ = try selectArchiveItem(named: "payload.bin", in: panel)
        model.copySelection()
        try await waitUntil("F5 copy finished") { model.mutationState == nil }

        let copiedURL = right.appendingPathComponent("payload.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedURL.path))
        let copiedData = try Data(contentsOf: copiedURL)
        XCTAssertEqual(copiedData, payload)
        XCTAssertEqual(SHA256.hash(data: copiedData), expectedDigest)
        XCTAssertNil(model.errorMessage)

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(try tempContents(in: tempRoot), [])
    }

    func testFailedQuarantineKeepsOuterArchiveAndDiscardsCopy() async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let inner = try await makeArchive(in: root, named: "inner.zip", format: .zip,
                                          files: ["note.txt": Data("note".utf8)])
        let outer = try await makeArchive(in: left, named: "outer.zip", format: .zip,
                                          files: ["inner.zip": try Data(contentsOf: inner)])
        try setQuarantine(testQuarantineValue, at: outer)
        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        for code in [EIO, ENOTSUP] {
            let calls = FileQuarantine.Calls(write: { _, _ in code }, storage: { _ in .unknown })
            panel.nestedArchiveMemberExtractor = { archive, path, identity, index, directory, cancellation, progress in
                do {
                    return try ArchiveIndex.extractMemberForViewer(
                        archiveURL: archive, memberPath: path, expectedIdentity: identity, cachedIndex: index,
                        into: directory, cancellation: cancellation, progress: progress, quarantineCalls: calls)
                } catch {
                    let output = directory.appendingPathComponent("inner.zip")
                    XCTAssertEqual(error as? FileQuarantineError, .failed(path: output.path, code: code))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
                    throw error
                }
            }
            _ = try selectArchiveItem(named: "inner.zip", in: panel)
            model.openSelection()
            try await waitForPanelArchiveNavigation(panel)
            XCTAssertNotNil(panel.loadError)
            XCTAssertEqual(panel.archiveBrowser?.archiveURL, outer)
            XCTAssertEqual(try tempContents(in: tempRoot), [])
        }
    }

    func testChangedSourceQuarantineDiscardsViewerCopy() async throws {
        let archive = try await makeArchive(in: root, named: "source.zip", format: .zip,
                                            files: ["note.txt": Data("note".utf8)])
        for index in [nil, try ArchiveIndex.open(archive)] {
            let first = OSAllocatedUnfairLock(initialState: true)
            let calls = FileQuarantine.Calls(read: { _ in
                let initial = first.withLock { value in defer { value = false }; return value }
                return initial ? (Data(), ENOATTR) : (testQuarantineValue, 0)
            })
            XCTAssertThrowsError(try ArchiveIndex.extractMemberForViewer(
                archiveURL: archive, memberPath: "note.txt", cachedIndex: index, into: root,
                quarantineCalls: calls)) { error in
                XCTAssertEqual(error as? ArchiveBrowserError, .sourceChanged)
            }
            XCTAssertEqual(try tempContents(in: root), ["source.zip"])
        }
    }

    func testViewerCopiesQuarantineWithAndWithoutIndex() async throws {
        let payload = Data("viewer".utf8)
        let archive = try await makeArchive(in: root, named: "source.tar.gz", format: .tarGz,
                                            files: ["note.txt": payload])
        try setQuarantine(testQuarantineValue, at: archive)
        for index in [nil, try ArchiveIndex.open(archive)] {
            let result = try ArchiveIndex.extractMemberForViewer(
                archiveURL: archive, memberPath: "note.txt", cachedIndex: index, into: root)
            guard case .extracted(let copy) = result else { return XCTFail("Missing viewer copy") }
            XCTAssertEqual(try Data(contentsOf: copy), payload)
            XCTAssertEqual(try quarantine(at: copy), testQuarantineValue)
            try FileManager.default.removeItem(at: copy)
        }
    }

    func testExtractCommandInsideNestedArchive() async throws {
        try await checkNestedExtraction(mark: nil)
    }

    func testQuarantineAcrossTwoNestedArchives() async throws {
        try await checkNestedExtraction(mark: testQuarantineValue)
    }

    private func checkNestedExtraction(mark: Data?) async throws {
        let (left, right, tempRoot) = try makeDirectories()
        let alpha = Data("alpha-content".utf8)
        let beta = Data("beta-content".utf8)
        let innerBytes = try Data(contentsOf: try await makeArchive(
            in: root, named: "inner.zip", format: .zip,
            files: ["alpha.txt": alpha, "sub/beta.txt": beta]
        ))
        let middle = try await makeArchive(in: root, named: "middle.zip", format: .zip,
                                           files: ["inner.zip": innerBytes])
        let outer = try await makeArchive(
            in: left, named: "outer.zip", format: .zip,
            files: ["middle.zip": try Data(contentsOf: middle)]
        )
        if let mark { try setQuarantine(mark, at: outer) }

        let originalPrompt = AppModel.runPrompt
        AppModel.runPrompt = { _ in .alertFirstButtonReturn }
        defer { AppModel.runPrompt = originalPrompt }

        let model = try await makeModel(leftDir: left, rightDir: right, tempRoot: tempRoot)
        let panel = model.leftPanel
        try await enterOuterArchive(outer, in: model)
        let extract = panel.nestedArchiveMemberExtractor
        panel.nestedArchiveMemberExtractor = { archive, path, identity, index, directory, cancellation, progress in
            let result = try extract(archive, path, identity, index, directory, cancellation, progress)
            if case .extracted(let copy) = result {
                XCTAssertEqual(try quarantine(at: copy), mark, "Before opening \(path)")
            }
            return result
        }
        for name in ["middle.zip", "inner.zip"] {
            _ = try selectArchiveItem(named: name, in: panel)
            model.openSelection()
            try await waitForPanelArchiveNavigation(panel)
            XCTAssertNil(panel.loadError)
            XCTAssertEqual(try quarantine(at: XCTUnwrap(panel.archiveBrowser?.archiveURL)), mark)
        }

        let innerArchiveURL = try XCTUnwrap(panel.archiveBrowser?.archiveURL)
        model.extractArchiveFromPanel(innerArchiveURL, source: .left, chooseDestination: false, otherPanel: true)
        try await waitUntil("extract all finished") { model.mutationState == nil }

        // Multi-top-level archive extracts into its own folder named `inner` (#196)
        let extractedRoot = right.appendingPathComponent("inner", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: extractedRoot.appendingPathComponent("alpha.txt")), alpha)
        XCTAssertEqual(try Data(contentsOf: extractedRoot.appendingPathComponent("sub/beta.txt")), beta)
        XCTAssertNil(model.errorMessage)

        for url in [extractedRoot, extractedRoot.appendingPathComponent("alpha.txt"),
                    extractedRoot.appendingPathComponent("sub"), extractedRoot.appendingPathComponent("sub/beta.txt")] {
            XCTAssertEqual(try quarantine(at: url), mark, url.lastPathComponent)
        }

        _ = try selectArchiveItem(named: "alpha.txt", in: panel)
        model.copySelection()
        try await waitUntil("F5 selection finished") { model.mutationState == nil }
        let copied = right.appendingPathComponent("alpha.txt")
        XCTAssertEqual(try Data(contentsOf: copied), alpha)
        XCTAssertEqual(try quarantine(at: copied), mark)
        XCTAssertNil(model.errorMessage)

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(try tempContents(in: tempRoot), [])
    }
}
