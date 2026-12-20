import CryptoKit
import Foundation
import Observation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

extension RangeCommanderTests {
    func testPathFieldFocusActivatesItsPanel() {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.activate(.right)
        model.pathFieldFocusChanged(true, in: .left)
        XCTAssertEqual(model.activePanel, .left)
        model.pathFieldFocusChanged(false, in: .right)
        XCTAssertEqual(model.activePanel, .left)
        model.pathFieldFocusChanged(true, in: .right)
        XCTAssertEqual(model.activePanel, .right)
    }

    func testDirectoryReaderSortsBySizeDescendingAfterDirectories() throws {
        let directory = try temporaryDirectory()
        let folder = directory.appendingPathComponent("folder", isDirectory: true)
        let small = directory.appendingPathComponent("small.bin")
        let large = directory.appendingPathComponent("large.bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: small.path, contents: Data(repeating: 0, count: 2))
        FileManager.default.createFile(atPath: large.path, contents: Data(repeating: 0, count: 20))

        let entries = try DirectoryReader().read(
            directory,
            showHidden: false,
            sortOrder: FileSortOrder(key: .size, ascending: false)
        )

        XCTAssertEqual(entries.map(\.name), ["folder", "large.bin", "small.bin"])
    }

    func testAppModelPersistsAndRestoresPanelSession() throws {
        let defaults = isolatedSessionDefaults()
        let leftDirectory = try temporaryDirectory()
        let rightDirectory = try temporaryDirectory()
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.directory = leftDirectory
        model.rightPanel.directory = rightDirectory
        model.leftPanel.setSortOrder(for: .size, ascending: false)
        model.rightPanel.setSortOrder(for: .modified, ascending: true)
        model.createTab(in: .left)
        model.leftPanel.directory = leftDirectory.appendingPathComponent("second", isDirectory: true)
        model.leftPanel.setSortOrder(for: .kind, ascending: false)
        model.activate(.right)
        model.persistPanelSession()

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.tabs(for: .left)[0].directory, leftDirectory.standardizedFileURL)
        XCTAssertEqual(restored.rightPanel.directory, rightDirectory.standardizedFileURL)
        XCTAssertEqual(restored.tabs(for: .left).count, 2)
        XCTAssertEqual(restored.tabs(for: .left)[0].sortOrder, FileSortOrder(key: .size, ascending: false))
        XCTAssertEqual(restored.tabs(for: .left)[1].directory, leftDirectory.appendingPathComponent("second", isDirectory: true).standardizedFileURL)
        XCTAssertEqual(restored.leftPanel.sortOrder, FileSortOrder(key: .kind, ascending: false))
        XCTAssertEqual(restored.rightPanel.sortOrder, FileSortOrder(key: .modified, ascending: true))
        XCTAssertEqual(restored.activePanel, .right)
    }

    func testShowHiddenLocalFilesDefaultsOffAndRestoresFromIsolatedDefaults() async throws {
        let freshModel = AppModel(userDefaults: isolatedSessionDefaults())
        XCTAssertFalse(freshModel.showHiddenLocalFiles)

        let numericDefaults = isolatedSessionDefaults()
        numericDefaults.set(1, forKey: "RangeCommander.showHiddenLocalFiles.v1")
        XCTAssertFalse(AppModel(userDefaults: numericDefaults).showHiddenLocalFiles)

        let defaults = isolatedSessionDefaults()
        let key = "RangeCommander.showHiddenLocalFiles.v1"
        defaults.set("invalid legacy value", forKey: key)
        let root = try temporaryDirectory()
        FileManager.default.createFile(atPath: root.appendingPathComponent(".hidden").path, contents: Data())

        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        XCTAssertFalse(model.showHiddenLocalFiles)
        try await waitForPanel(model.leftPanel)
        XCTAssertFalse(model.leftPanel.entries.contains { $0.name == ".hidden" })

        model.setShowHiddenLocalFiles(true)
        try await waitForPanel(model.leftPanel)
        XCTAssertTrue(model.leftPanel.entries.contains { $0.name == ".hidden" })
        let restored = AppModel(userDefaults: defaults)
        XCTAssertTrue(restored.showHiddenLocalFiles)
        try await waitForPanel(restored.leftPanel)
        XCTAssertTrue(restored.leftPanel.entries.contains { $0.name == ".hidden" })
    }

    func testShowHiddenLocalFilesReloadsEveryLocalTabAndUpdatesSelection() async throws {
        let root = try temporaryDirectory()
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let visibleURL = root.appendingPathComponent("visible.txt")
        let hiddenURL = root.appendingPathComponent(".hidden.txt")
        FileManager.default.createFile(atPath: visibleURL.path, contents: Data())
        FileManager.default.createFile(atPath: hiddenURL.path, contents: Data())
        let model = AppModel(userDefaults: isolatedSessionDefaults())

        model.leftPanel.navigate(to: child)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [visibleURL.path]
        model.createTab(in: .left)
        model.leftPanel.navigate(to: root)
        model.createTab(in: .right)
        model.rightPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        let tabs = model.tabs(for: .left) + model.tabs(for: .right)
        let originalDirectories = tabs.map(\.directory)
        let originalHistoryState = tabs.map { [$0.canGoBack, $0.canGoForward] }
        XCTAssertTrue(originalHistoryState.contains { $0[0] })
        model.activate(.right)

        model.setShowHiddenLocalFiles(true)
        for tab in tabs { try await waitForPanel(tab) }
        XCTAssertTrue(tabs.allSatisfy { $0.entries.contains { $0.name == ".hidden.txt" } })
        XCTAssertEqual(tabs[0].selection, [visibleURL.path])
        XCTAssertEqual(tabs.map(\.directory), originalDirectories)
        XCTAssertEqual(tabs.map { [$0.canGoBack, $0.canGoForward] }, originalHistoryState)
        XCTAssertEqual(model.activePanel, .right)

        model.rightPanel.selection = [hiddenURL.path]
        model.setShowHiddenLocalFiles(false)
        for tab in tabs { try await waitForPanel(tab) }
        XCTAssertTrue(tabs.allSatisfy { !$0.entries.contains { $0.name == ".hidden.txt" } })
        XCTAssertTrue(model.rightPanel.selection.isEmpty)
        XCTAssertEqual(tabs[0].selection, [visibleURL.path])
        XCTAssertEqual(tabs.map(\.directory), originalDirectories)
        XCTAssertEqual(tabs.map { [$0.canGoBack, $0.canGoForward] }, originalHistoryState)
        XCTAssertEqual(model.activePanel, .right)
    }

    func testShowHiddenLocalFilesDoesNotFilterOrReloadRemoteListings() throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let location = try RemoteLocation(scheme: .ftp, host: "listing.example.test")
        let backend = DisconnectCountingFTPBackend()
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: backend),
            location: location,
            session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: ".remote-hidden", isDirectory: false, size: 1, modified: nil)]
        )
        let remotePanel = model.rightPanel
        model.setShowHiddenLocalFiles(true)
        XCTAssertEqual(remotePanel.entries.map(\.name), [".remote-hidden"])
        XCTAssertTrue(remotePanel.isRemoteReadOnly)
        XCTAssertTrue(model.showHiddenLocalFiles)
    }

    func testShowHiddenLocalFilesNeverChangesSMBMountedDirectoryListing() async throws {
        let mountRoot = try temporaryDirectory()
        FileManager.default.createFile(
            atPath: mountRoot.appendingPathComponent(".remote-hidden").path,
            contents: Data()
        )
        FileManager.default.createFile(
            atPath: mountRoot.appendingPathComponent("remote-visible").path,
            contents: Data()
        )
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.setShowHiddenLocalFiles(true)
        let panel = model.leftPanel
        panel.attachRemoteReadOnly(at: mountRoot, label: "SMB")
        panel.load()
        try await waitForPanel(panel)

        XCTAssertTrue(panel.isRemoteReadOnly)
        XCTAssertTrue(panel.entries.contains { $0.name == "remote-visible" })
        XCTAssertFalse(panel.entries.contains { $0.name == ".remote-hidden" })
    }

    func testAppModelRestoresIndependentPerTabBackAndForwardHistory() async throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let a = root.appendingPathComponent("A", isDirectory: true)
        let b = root.appendingPathComponent("B", isDirectory: true)
        let c = root.appendingPathComponent("C", isDirectory: true)
        let d = root.appendingPathComponent("D", isDirectory: true)
        let e = root.appendingPathComponent("E", isDirectory: true)
        for directory in [a, b, c, d, e] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        let model = AppModel(userDefaults: defaults)
        let firstTab = model.activePanel(for: .left)
        for directory in [a, b, c] {
            firstTab.navigate(to: directory)
            try await waitForPanel(firstTab)
        }
        firstTab.goBack()
        try await waitForPanel(firstTab)
        XCTAssertEqual(firstTab.directory, b.standardizedFileURL)
        XCTAssertTrue(firstTab.canGoForward)

        model.createTab(in: .left)
        let secondTab = model.activePanel(for: .left)
        for directory in [d, e] {
            secondTab.navigate(to: directory)
            try await waitForPanel(secondTab)
        }
        model.activateTab(firstTab, in: .left)
        model.persistPanelSession()

        let restored = AppModel(userDefaults: defaults)
        let restoredFirst = restored.tabs(for: .left)[0]
        let restoredSecond = restored.tabs(for: .left)[1]
        try await waitForPanel(restoredFirst)
        try await waitForPanel(restoredSecond)
        XCTAssertEqual(restoredFirst.directory, b.standardizedFileURL)
        XCTAssertTrue(restoredFirst.canGoForward)
        XCTAssertTrue(restoredFirst.canGoBack)
        XCTAssertEqual(restoredSecond.directory, e.standardizedFileURL)
        XCTAssertTrue(restoredSecond.canGoBack)
        XCTAssertFalse(restoredSecond.canGoForward)

        restoredFirst.goForward()
        try await waitForPanel(restoredFirst)
        XCTAssertEqual(restoredFirst.directory, c.standardizedFileURL)
        restoredFirst.goBack()
        try await waitForPanel(restoredFirst)
        restoredFirst.navigate(to: d)
        try await waitForPanel(restoredFirst)
        XCTAssertFalse(restoredFirst.canGoForward)

        restoredSecond.goBack()
        try await waitForPanel(restoredSecond)
        XCTAssertEqual(restoredSecond.directory, d.standardizedFileURL)
    }

    func testDirectNavigationOnActiveTabPersistsCurrentPathAndHistoryWithoutTabSwitch() async throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let a = root.appendingPathComponent("A", isDirectory: true)
        let b = root.appendingPathComponent("B", isDirectory: true)
        let c = root.appendingPathComponent("C", isDirectory: true)
        let d = root.appendingPathComponent("D", isDirectory: true)
        for directory in [a, b, c, d] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        let model = AppModel(userDefaults: defaults)
        model.createTab(in: .left)
        let activeTab = model.leftPanel
        for directory in [a, b, c] {
            activeTab.navigate(to: directory)
            try await waitForPanel(activeTab)
        }
        activeTab.goBack()
        try await waitForPanel(activeTab)
        XCTAssertEqual(activeTab.directory, b.standardizedFileURL)
        XCTAssertTrue(activeTab.canGoForward)

        // This models entering a path and pressing Return in the active tab.
        // No tab activation or explicit session save should be needed.
        activeTab.navigate(to: d)
        try await waitForPanel(activeTab)

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.tabs(for: .left).count, 2)
        let restoredTab = restored.leftPanel
        try await waitForPanel(restoredTab)
        XCTAssertEqual(restoredTab.directory, d.standardizedFileURL)
        XCTAssertTrue(restoredTab.canGoBack)
        XCTAssertFalse(restoredTab.canGoForward)

        restoredTab.goBack()
        try await waitForPanel(restoredTab)
        XCTAssertEqual(restoredTab.directory, b.standardizedFileURL)
        XCTAssertTrue(restoredTab.canGoForward)
        restoredTab.goForward()
        try await waitForPanel(restoredTab)
        XCTAssertEqual(restoredTab.directory, d.standardizedFileURL)
    }

    func testAppModelMigratesOldTabLayoutAndIgnoresCorruptHistory() throws {
        let defaults = isolatedSessionDefaults()
        let left = try temporaryDirectory()
        let right = try temporaryDirectory()
        let oldLayout: [String: Any] = [
            "left": [["path": left.path, "sortKey": "size", "sortAscending": false]],
            "right": [["path": right.path, "sortKey": "modified", "sortAscending": true]],
            "leftActiveIndex": 0,
            "rightActiveIndex": 0,
            "activePanel": "right"
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: oldLayout), forKey: "RangeCommander.tabs.v1")

        let migrated = AppModel(userDefaults: defaults)
        XCTAssertEqual(migrated.leftPanel.directory, left.standardizedFileURL)
        XCTAssertEqual(migrated.leftPanel.sortOrder, FileSortOrder(key: .size, ascending: false))
        XCTAssertFalse(migrated.leftPanel.canGoBack)
        XCTAssertFalse(migrated.leftPanel.canGoForward)
        XCTAssertFalse(migrated.rightPanel.canGoBack)
        XCTAssertFalse(migrated.rightPanel.canGoForward)

        let corruptHistoryLayout: [String: Any] = [
            "left": [[
                "path": left.path,
                "sortKey": "kind",
                "sortAscending": false,
                "backHistory": ["/previous", 42],
                "forwardHistory": ["relative/path"]
            ]],
            "right": [["path": right.path, "sortKey": "name", "sortAscending": true]],
            "leftActiveIndex": 0,
            "rightActiveIndex": 0,
            "activePanel": "left"
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: corruptHistoryLayout), forKey: "RangeCommander.tabs.v1")

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.leftPanel.directory, left.standardizedFileURL)
        XCTAssertEqual(restored.leftPanel.sortOrder, FileSortOrder(key: .kind, ascending: false))
        XCTAssertFalse(restored.leftPanel.canGoBack)
        XCTAssertFalse(restored.leftPanel.canGoForward)
        XCTAssertEqual(restored.rightPanel.directory, right.standardizedFileURL)
    }

    func testAppModelFallsBackToHomeWhenRestoredDirectoryNoLongerExists() async throws {
        let defaults = isolatedSessionDefaults()
        let staleDirectory = try temporaryDirectory()
        try FileManager.default.removeItem(at: staleDirectory)
        let validDirectory = try temporaryDirectory()
        defaults.set(staleDirectory.path, forKey: "RangeCommander.panel.left.path")
        defaults.set(validDirectory.path, forKey: "RangeCommander.panel.right.path")

        let model = AppModel(userDefaults: defaults)

        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        XCTAssertEqual(model.leftPanel.directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertEqual(model.rightPanel.directory, validDirectory.standardizedFileURL)
    }

    func testRestoredTabWithMissingFolderOpensNearestExistingAncestorOrHome() async throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let existing = root.appendingPathComponent("existing", isDirectory: true)
        let denied = root.appendingPathComponent("denied", isDirectory: true)
        for directory in [existing, denied] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        XCTAssertEqual(chmod(denied.path, 0), 0)
        defer { _ = chmod(denied.path, 0o700) }
        let stale = existing.appendingPathComponent("gone/deeper", isDirectory: true)
        let unpluggedVolume = "/Volumes/__rc_issue181_\(UUID().uuidString)__/folder"
        let unopened = "/__rc_issue181__/unopened-share/subfolder"
        func tab(_ path: String) -> [String: Any] {
            ["path": path, "sortKey": "name", "sortAscending": true,
             "backHistory": [unopened], "forwardHistory": [unopened + "/next"]]
        }
        let layout: [String: Any] = [
            "left": [tab(stale.path), tab(unpluggedVolume)],
            "right": [tab(denied.path)],
            "leftActiveIndex": 0, "rightActiveIndex": 0, "activePanel": "left"
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: layout), forKey: "RangeCommander.tabs.v1")

        let model = AppModel(userDefaults: defaults)
        let missingTab = model.tabs(for: .left)[0]
        let volumeTab = model.tabs(for: .left)[1]
        let deniedTab = model.rightPanel
        for panel in [missingTab, volumeTab, deniedTab] { try await waitForPanel(panel) }

        XCTAssertEqual(missingTab.directory, existing.standardizedFileURL)
        XCTAssertEqual(missingTab.pathText, existing.standardizedFileURL.path)
        XCTAssertNil(missingTab.loadError)
        XCTAssertEqual(volumeTab.directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertNil(volumeTab.loadError)
        for panel in [missingTab, volumeTab] {
            XCTAssertEqual(panel.savedLocalBackHistory, [unopened])
            XCTAssertEqual(panel.savedLocalForwardHistory, [unopened + "/next"])
        }
        // Only a missing folder falls back; a permission request stays visible.
        XCTAssertEqual(deniedTab.directory, denied.standardizedFileURL)
        XCTAssertEqual(deniedTab.permissionTarget, denied.standardizedFileURL)
        XCTAssertNotNil(deniedTab.loadError)

        let persisted = try XCTUnwrap(defaults.data(forKey: "RangeCommander.tabs.v1"))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        let savedLeft = try XCTUnwrap(saved["left"] as? [[String: Any]])
        XCTAssertEqual(savedLeft.map { $0["path"] as? String },
                       [existing.standardizedFileURL.path, FolderPermissionStore.userHomeDirectory.standardizedFileURL.path])
    }

    func testNavigationHistoryIsCappedInMemoryAndInSavedSession() async throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let directories = try (0..<60).map { index in
            let directory = root.appendingPathComponent("folder\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            return directory.standardizedFileURL
        }
        let model = AppModel(userDefaults: defaults)
        let panel = model.leftPanel
        try await waitForPanel(panel)
        for directory in directories {
            panel.navigate(to: directory)
            try await waitForPanel(panel)
        }
        // The newest 50 entries remain: the 9 oldest folders and the start folder are dropped.
        let expectedBack = directories[9..<59].map(\.path)
        XCTAssertEqual(panel.backHistoryMenu.count, 50)
        XCTAssertEqual(panel.savedLocalBackHistory, expectedBack)

        let persisted = try XCTUnwrap(defaults.data(forKey: "RangeCommander.tabs.v1"))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        let savedLeft = try XCTUnwrap((saved["left"] as? [[String: Any]])?.first)
        XCTAssertEqual(savedLeft["backHistory"] as? [String], expectedBack)

        panel.navigateHistory(back: true, count: 50)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, directories[9])
        XCTAssertEqual(panel.forwardHistoryMenu.count, 50)
        XCTAssertTrue(panel.savedLocalBackHistory.isEmpty)
    }

    func testOverlongSavedHistoryIsTrimmedToNewestEntriesOnLoad() async throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        // Saved history is never visited on restore, so these paths need not exist.
        let back = (0..<120).map { "/__rc_issue181__/back/\($0)" }
        let forward = (0..<120).map { "/__rc_issue181__/forward/\($0)" }
        let layout: [String: Any] = [
            "left": [["path": root.path, "sortKey": "name", "sortAscending": true,
                      "backHistory": back, "forwardHistory": forward]],
            "right": [["path": root.path, "sortKey": "name", "sortAscending": true]],
            "leftActiveIndex": 0, "rightActiveIndex": 0, "activePanel": "left"
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: layout), forKey: "RangeCommander.tabs.v1")

        let model = AppModel(userDefaults: defaults)
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.savedLocalBackHistory, Array(back.suffix(50)))
        XCTAssertEqual(model.leftPanel.savedLocalForwardHistory, Array(forward.suffix(50)))

        let persisted = try XCTUnwrap(defaults.data(forKey: "RangeCommander.tabs.v1"))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        let savedLeft = try XCTUnwrap((saved["left"] as? [[String: Any]])?.first)
        XCTAssertEqual(savedLeft["backHistory"] as? [String], Array(back.suffix(50)))
        XCTAssertEqual(savedLeft["forwardHistory"] as? [String], Array(forward.suffix(50)))
    }

    func testAppModelSessionPreferencesDoNotWriteToStandardDefaults() throws {
        let defaults = isolatedSessionDefaults()
        let standardDefaults = UserDefaults.standard
        let sessionKeys = ["RangeCommander.tabs.v1"]
        let standardValuesBefore = sessionKeys.map { standardDefaults.object(forKey: $0) }
        let leftDirectory = try temporaryDirectory()
        let rightDirectory = try temporaryDirectory()

        let model = AppModel(userDefaults: defaults)
        model.leftPanel.directory = leftDirectory
        model.rightPanel.directory = rightDirectory
        model.persistPanelSession()

        let persisted = try XCTUnwrap(defaults.data(forKey: sessionKeys[0]))
        let layout = try XCTUnwrap(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        let leftTabs = try XCTUnwrap(layout["left"] as? [[String: Any]])
        let rightTabs = try XCTUnwrap(layout["right"] as? [[String: Any]])
        XCTAssertEqual(leftTabs.first?["path"] as? String, leftDirectory.path)
        XCTAssertEqual(rightTabs.first?["path"] as? String, rightDirectory.path)
        for (key, previousValue) in zip(sessionKeys, standardValuesBefore) {
            let currentValue = standardDefaults.object(forKey: key)
            if let previousValue {
                XCTAssertTrue((currentValue as? NSObject)?.isEqual(previousValue) == true)
            } else {
                XCTAssertNil(currentValue)
            }
        }
    }

    func testAppModelObservationTracksPropertiesIndependently() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)

        var activePanelInvalidations = 0
        var mutationStateInvalidations = 0
        var rightSelectionInvalidations = 0

        withObservationTracking {
            _ = model.activePanel
            _ = model.leftTabs
        } onChange: {
            activePanelInvalidations += 1
        }
        withObservationTracking {
            _ = model.mutationState
        } onChange: {
            mutationStateInvalidations += 1
        }
        withObservationTracking {
            _ = model.rightPanel.selection
        } onChange: {
            rightSelectionInvalidations += 1
        }

        let transfer = MutationState(
            id: UUID(),
            progress: MutationProgress(kind: .copy, completed: 1, total: 2, completedBytes: 512, totalBytes: 1024)
        )
        model.mutationState = transfer
        model.showSearchSheet = true
        model.presentError("unrelated")
        model.leftPanel.selection = ["synthetic-left-item"]

        XCTAssertEqual(mutationStateInvalidations, 1, "Mutation updates should invalidate observers of mutationState")
        XCTAssertEqual(activePanelInvalidations, 0, "Unrelated transfer, sheet, error, and left selection updates must not invalidate pane/tab observers")
        XCTAssertEqual(rightSelectionInvalidations, 0, "Left panel selection changes must not invalidate right panel selection observers")

        var duplicateMutationInvalidations = 0
        withObservationTracking {
            _ = model.mutationState
        } onChange: {
            duplicateMutationInvalidations += 1
        }
        model.mutationState = transfer
        XCTAssertEqual(duplicateMutationInvalidations, 0, "Equatable @Observable properties should skip redundant invalidations for identical values")
    }
}
