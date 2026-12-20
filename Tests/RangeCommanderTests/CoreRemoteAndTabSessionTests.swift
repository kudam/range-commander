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
    func testFTPManagerRestoresSelectedSavedProfileAndPassiveModeWithoutPasswordOrConnection() throws {
        let defaults = isolatedSessionDefaults()
        let profiles = [
            FTPConnectionProfile(name: "One", host: "one.example.test", port: 990, path: "/", username: "alice", protocolKind: .ftps),
            FTPConnectionProfile(name: "Two", host: "two.example.test", port: 21, path: "/incoming", username: "bob", protocolKind: .ftp)
        ]
        let profileStore = FTPProfileStore(defaults: defaults)
        let preferences = FTPManagerPreferencesStore(defaults: defaults)
        profileStore.save(profiles)
        preferences.saveSelectedProfileID(profiles[1].id)
        preferences.savePassiveMode(false)

        let manager = FTPConnectionManagerModel(profileStore: profileStore, preferencesStore: preferences, credentialStore: FakeFTPProfileCredentialStore())
        XCTAssertEqual(manager.selectedProfileID, profiles[1].id)
        XCTAssertEqual(manager.draft.host, profiles[1].host)
        XCTAssertFalse(manager.draft.passiveMode)
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertFalse(manager.isConnected)

        manager.draft.password = "temporary password"
        XCTAssertTrue(manager.saveProfile())
        let storedProfiles = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: FTPProfileStore.storageKey))) as? [[String: Any]])
        XCTAssertTrue(storedProfiles.allSatisfy { $0["password"] == nil })

        let restored = FTPConnectionManagerModel(profileStore: profileStore, preferencesStore: preferences, credentialStore: FakeFTPProfileCredentialStore())
        XCTAssertEqual(restored.selectedProfileID, profiles[1].id)
        XCTAssertFalse(restored.draft.passiveMode)
        XCTAssertTrue(restored.draft.password.isEmpty)
        XCTAssertFalse(restored.isConnected)

        restored.draft.passiveMode = true
        XCTAssertTrue(preferences.loadPassiveMode())
        defaults.removeObject(forKey: FTPManagerPreferencesStore.passiveModeKey)
        XCTAssertTrue(preferences.loadPassiveMode())
        defaults.set("invalid", forKey: FTPManagerPreferencesStore.passiveModeKey)
        XCTAssertTrue(preferences.loadPassiveMode())
    }

    func testFTPManagerCanSaveSecondProfileAfterEditingPathField() throws {
        let defaults = isolatedSessionDefaults()
        let store = FTPProfileStore(defaults: defaults)
        let manager = FTPConnectionManagerModel(
            profileStore: store,
            preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
            credentialStore: FakeFTPProfileCredentialStore()
        )

        manager.draft.name = "Fix QA One"
        manager.draft.host = "one.example.test"
        manager.draft.port = "21"
        manager.draft.path = "/one"
        manager.draft.username = "qa"
        XCTAssertTrue(manager.saveProfile())

        manager.newProfile()
        manager.draft.name = "Fix QA Two"
        manager.draft.host = "two.example.test"
        manager.draft.port = "2121"
        manager.draft.path = "/two"
        manager.draft.username = "qa-two"
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertTrue(manager.saveProfile())

        XCTAssertEqual(manager.profiles.count, 2)
        XCTAssertEqual(manager.profiles[1].name, "Fix QA Two")
        XCTAssertEqual(manager.profiles[1].host, "two.example.test")
        XCTAssertEqual(manager.profiles[1].port, 2121)
        XCTAssertEqual(manager.profiles[1].path, "/two")
        XCTAssertEqual(manager.profiles[1].username, "qa-two")
        XCTAssertEqual(manager.selectedProfileID, manager.profiles[1].id)
    }

    func testFTPManagerFallsBackAndUpdatesStoredSelectionWhenProfileIsDeleted() throws {
        let defaults = isolatedSessionDefaults()
        let profiles = [
            FTPConnectionProfile(name: "One", host: "one.example.test", port: 990, path: "/", username: "alice", protocolKind: .ftps),
            FTPConnectionProfile(name: "Two", host: "two.example.test", port: 990, path: "/", username: "bob", protocolKind: .ftps)
        ]
        let profileStore = FTPProfileStore(defaults: defaults)
        let preferences = FTPManagerPreferencesStore(defaults: defaults)
        profileStore.save(profiles)
        preferences.saveSelectedProfileID(UUID())

        let manager = FTPConnectionManagerModel(profileStore: profileStore, preferencesStore: preferences, credentialStore: FakeFTPProfileCredentialStore())
        XCTAssertEqual(manager.selectedProfileID, profiles[0].id)
        XCTAssertEqual(preferences.loadSelectedProfileID(), profiles[0].id)

        manager.selectProfile(profiles[1])
        XCTAssertEqual(preferences.loadSelectedProfileID(), profiles[1].id)
        manager.deleteSelectedProfile()
        XCTAssertEqual(manager.selectedProfileID, profiles[0].id)
        XCTAssertEqual(preferences.loadSelectedProfileID(), profiles[0].id)

        manager.deleteSelectedProfile()
        XCTAssertNil(manager.selectedProfileID)
        XCTAssertNil(preferences.loadSelectedProfileID())
        XCTAssertNil(FTPConnectionManagerModel(profileStore: profileStore, preferencesStore: preferences, credentialStore: FakeFTPProfileCredentialStore()).selectedProfileID)
    }

    func testMoveActiveTabPreservesIdentityAndPersistsOrder() throws {
        let root = try temporaryDirectory()
        let firstDirectory = root.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = root.appendingPathComponent("second", isDirectory: true)
        let thirdDirectory = root.appendingPathComponent("third", isDirectory: true)
        for directory in [firstDirectory, secondDirectory, thirdDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let defaults = isolatedSessionDefaults()
        let model = AppModel(userDefaults: defaults)
        let first = model.activePanel(for: .left)
        first.navigate(to: firstDirectory)
        model.createTab(in: .left)
        let second = model.activePanel(for: .left)
        second.navigate(to: secondDirectory)
        model.createTab(in: .left)
        let third = model.activePanel(for: .left)
        third.navigate(to: thirdDirectory)
        let right = model.activePanel(for: .right)
        XCTAssertFalse(model.canMoveActiveTab(in: .left, by: 1))
        model.moveActiveTab(in: .left, by: -1)
        XCTAssertEqual(model.tabs(for: .left).map(\.id), [first.id, third.id, second.id])
        XCTAssertTrue(model.activePanel(for: .left) === third)
        XCTAssertTrue(model.tabs(for: .left)[1] === third)
        XCTAssertTrue(model.activePanel(for: .right) === right)
        model.moveActiveTab(in: .left, by: -1)
        XCTAssertFalse(model.canMoveActiveTab(in: .left, by: -1))
        model.moveActiveTab(in: .left, by: 1)
        XCTAssertEqual(model.tabs(for: .left).map(\.id), [first.id, third.id, second.id])
        let restored = AppModel(userDefaults: defaults)
        // Restored URLs are explicit directory URLs; compare the folders, not the trailing slash.
        XCTAssertEqual(restored.tabs(for: .left).map(\.directory.path), model.tabs(for: .left).map(\.directory.path))
    }

    func testTabReplacementDoesNotRequestPathEditingButExplicitRequestDoes() {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let original = model.activePanel(for: .left)
        let originalSignal = original.pathEditSignal
        model.createTab(in: .left)
        let newTab = model.activePanel(for: .left)
        let newSignal = newTab.pathEditSignal
        XCTAssertFalse(newSignal.requestsEditing(after: originalSignal))
        model.activateTab(original, in: .left)
        XCTAssertFalse(original.pathEditSignal.requestsEditing(after: newSignal))
        original.requestPathEditing()
        XCTAssertTrue(original.pathEditSignal.requestsEditing(after: originalSignal))
        XCTAssertFalse(original.pathEditSignal.requestsEditing(after: original.pathEditSignal))
        model.activateTab(newTab, in: .left)
        XCTAssertFalse(newTab.pathEditSignal.requestsEditing(after: original.pathEditSignal))
    }

    func testTabsKeepPanelStateIndependentAndClosingLastTabLeavesHome() throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftOriginal = model.activePanel(for: .left)
        let rightOriginal = model.activePanel(for: .right)
        model.createTab(in: .left)
        let leftNew = model.activePanel(for: .left)
        XCTAssertNotEqual(leftOriginal.id, leftNew.id)
        XCTAssertEqual(leftNew.directory, leftOriginal.directory)
        XCTAssertTrue(leftNew.selection.isEmpty)
        XCTAssertFalse(leftNew.canGoBack)
        XCTAssertEqual(model.activePanel(for: .right).id, rightOriginal.id)

        XCTAssertTrue(model.closeTab(leftNew, in: .left))
        XCTAssertEqual(model.activePanel(for: .left).id, leftOriginal.id)
        XCTAssertTrue(model.closeTab(leftOriginal, in: .left))
        XCTAssertEqual(model.tabs(for: .left).count, 1)
        XCTAssertFalse(model.activePanel(for: .left).isRemoteReadOnly)
        XCTAssertEqual(model.activePanel(for: .left).directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertEqual(model.activePanel(for: .right).id, rightOriginal.id)
    }

    func testTabSwitchingPreservesNavigationHistorySelectionAndSort() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let firstDirectory = try temporaryDirectory()
        let secondDirectory = try temporaryDirectory()
        let firstFile = firstDirectory.appendingPathComponent("keep.txt")
        FileManager.default.createFile(atPath: firstFile.path, contents: Data("keep".utf8))
        let firstTab = model.activePanel(for: .left)
        firstTab.navigate(to: firstDirectory)
        try await waitForPanel(firstTab)
        firstTab.selection = [try FileEntry(url: firstFile).id]
        firstTab.setSortOrder(for: .size, ascending: false)
        firstTab.openQuickSearch()

        model.createTab(in: .left)
        let secondTab = model.activePanel(for: .left)
        XCTAssertTrue(secondTab.selection.isEmpty)
        XCTAssertFalse(secondTab.canGoBack)
        secondTab.navigate(to: secondDirectory)
        try await waitForPanel(secondTab)
        XCTAssertTrue(secondTab.selection.isEmpty)

        model.activateTab(firstTab, in: .left)
        XCTAssertEqual(firstTab.directory, firstDirectory.standardizedFileURL)
        XCTAssertEqual(firstTab.selection, [try FileEntry(url: firstFile).id])
        XCTAssertEqual(firstTab.sortOrder, FileSortOrder(key: .size, ascending: false))
        XCTAssertTrue(firstTab.canGoBack)
        XCTAssertFalse(firstTab.isQuickSearchPresented)
        XCTAssertEqual(secondTab.directory, secondDirectory.standardizedFileURL)
    }

    func testLiveFiltersPersistIndependentlyAcrossPanesAndTabsWithCounts() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftDirectory = try temporaryDirectory()
        let rightDirectory = try temporaryDirectory()
        let leftMatch = leftDirectory.appendingPathComponent("left-match.txt")
        let leftOther = leftDirectory.appendingPathComponent("left-other.txt")
        let rightMatch = rightDirectory.appendingPathComponent("right-match.txt")
        let rightOther = rightDirectory.appendingPathComponent("right-other.txt")
        for file in [leftMatch, leftOther, rightMatch, rightOther] {
            try Data().write(to: file)
        }

        let leftTab = model.activePanel(for: .left)
        let rightTab = model.activePanel(for: .right)
        leftTab.navigate(to: leftDirectory)
        rightTab.navigate(to: rightDirectory)
        try await waitForPanel(leftTab)
        try await waitForPanel(rightTab)

        leftTab.quickSearchQuery = "left-match"
        rightTab.quickSearchQuery = "right-other"
        XCTAssertEqual(leftTab.visibleEntries.map(\.url), [leftMatch])
        XCTAssertEqual(leftTab.visibleEntries.count, 1)
        XCTAssertEqual(leftTab.entries.count, 2)
        XCTAssertEqual(rightTab.visibleEntries.map(\.url), [rightOther])
        XCTAssertEqual(rightTab.visibleEntries.count, 1)
        XCTAssertEqual(rightTab.entries.count, 2)
        for language in ["cs", "en"] {
            let locale = Locale(identifier: language)
            let panelLabel = L10n.string("panel.left", locale: locale)
            let status = L10n.string("status.filteredPanelItems", locale: locale, panelLabel, 1, 2)
            XCTAssertTrue(status.contains(panelLabel))
            XCTAssertTrue(status.contains("1/2"))
        }

        model.activate(.right)
        XCTAssertEqual(model.active.id, rightTab.id)
        XCTAssertEqual(leftTab.quickSearchQuery, "left-match")
        XCTAssertEqual(rightTab.quickSearchQuery, "right-other")
        model.activate(.left)
        XCTAssertEqual(model.active.id, leftTab.id)
        XCTAssertEqual(leftTab.visibleEntries.count, 1)
        XCTAssertEqual(leftTab.entries.count, 2)

        model.createTab(in: .left)
        let siblingTab = model.activePanel(for: .left)
        try await waitForPanel(siblingTab)
        XCTAssertEqual(siblingTab.quickSearchQuery, "")
        siblingTab.quickSearchQuery = "left-other"
        XCTAssertEqual(siblingTab.visibleEntries.map(\.url), [leftOther])
        XCTAssertEqual(siblingTab.visibleEntries.count, 1)
        XCTAssertEqual(siblingTab.entries.count, 2)

        model.activateTab(leftTab, in: .left)
        XCTAssertEqual(leftTab.id, model.activePanel(for: .left).id)
        XCTAssertEqual(leftTab.quickSearchQuery, "left-match")
        XCTAssertEqual(leftTab.visibleEntries.map(\.url), [leftMatch])
        model.activateTab(siblingTab, in: .left)
        XCTAssertEqual(siblingTab.id, model.activePanel(for: .left).id)
        XCTAssertEqual(siblingTab.quickSearchQuery, "left-other")
        XCTAssertEqual(siblingTab.visibleEntries.map(\.url), [leftOther])
        XCTAssertEqual(rightTab.quickSearchQuery, "right-other")
    }

    func testClosingActiveTabSelectsRightNeighborAndCyclingWraps() throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let first = model.activePanel(for: .left)
        model.createTab(in: .left)
        let second = model.activePanel(for: .left)
        model.createTab(in: .left)
        let third = model.activePanel(for: .left)

        model.cycleTab(in: .left, by: 1)
        XCTAssertEqual(model.activePanel(for: .left).id, first.id)
        model.activateTab(second, in: .left)
        XCTAssertTrue(model.closeTab(second, in: .left))
        XCTAssertEqual(model.activePanel(for: .left).id, third.id)
        XCTAssertEqual(model.activePanel, .left)
    }

    func testLateFTPConnectionForClosedTabIsDisconnectedInsteadOfAttached() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let target = model.activePanel(for: .left)
        model.createTab(in: .left)
        XCTAssertTrue(model.closeTab(target, in: .left))

        let location = try RemoteLocation(scheme: .ftps, host: "late.example.test")
        let session = RemoteSession(location: location)
        let backend = DisconnectCountingFTPBackend()
        let service = FTPConnectionService(backend: backend)
        XCTAssertFalse(model.attachFTPConnection(
            service: service,
            location: location,
            session: session,
            initialEntries: [],
            to: target,
            in: .left
        ))
        try await backend.waitUntilDisconnected()
        let disconnectCount = await backend.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
        XCTAssertFalse(model.activePanel(for: .left).isRemoteReadOnly)
    }

    func testFTPCardIsDisconnectedOnCloseAndNeverRestoredAsRemote() async throws {
        let defaults = isolatedSessionDefaults()
        let model = AppModel(userDefaults: defaults)
        let tab = model.activePanel(for: .left)
        let location = try RemoteLocation(scheme: .ftps, host: "restore.example.test")
        let backend = DisconnectCountingFTPBackend()
        tab.attachFTPReadOnly(
            service: FTPConnectionService(backend: backend),
            location: location,
            session: RemoteSession(location: location),
            initialEntries: []
        )
        model.persistPanelSession()

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.tabs(for: .left).count, 1)
        XCTAssertFalse(restored.activePanel(for: .left).isRemoteReadOnly)
        XCTAssertEqual(restored.activePanel(for: .left).directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)

        XCTAssertTrue(model.closeTab(tab, in: .left))
        try await backend.waitUntilDisconnected()
        let disconnectCount = await backend.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
    }

    func testRestoredTabKeepsUnavailableLocalPathForNormalAccessError() async throws {
        let defaults = isolatedSessionDefaults()
        // A missing folder falls back to its nearest existing ancestor (#181); an access
        // error keeps the saved path and its error.
        let unavailable = try temporaryDirectory()
        XCTAssertEqual(chmod(unavailable.path, 0), 0)
        defer { _ = chmod(unavailable.path, 0o700) }
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.directory = unavailable
        model.persistPanelSession()

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.leftPanel.directory.path, unavailable.standardizedFileURL.path)
        try await waitForPanel(restored.leftPanel)
        XCTAssertNotNil(restored.leftPanel.loadError)
    }

    func testLateSMBCompletionForClosedTabDoesNotAttachToAnotherTab() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let target = model.activePanel(for: .left)
        model.createTab(in: .left)
        XCTAssertTrue(model.closeTab(target, in: .left))
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let mount = try temporaryDirectory()
        let session = SMBRemoteSession(location: location, mountURL: mount)

        try await model.finishSMBConnection(for: .left, targetTabID: target.id, session: session)

        XCTAssertFalse(model.activePanel(for: .left).isRemoteReadOnly)
        XCTAssertNil(model.errorMessage)
    }

    func testRecentSMBServerStoresOnlyHostAndShare() throws {
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://nas.example/share/folder")))
        XCTAssertEqual(AppModel.recentSMBAddress(for: location), "smb://nas.example/share")
        XCTAssertThrowsError(try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://user:secret@nas.example/share"))))
    }

    func testSMBRecentServerPersistsAndMountIsWritableLocalPanel() async throws {
        let defaults = isolatedSessionDefaults()
        let mount = try temporaryDirectory()
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share/folder")))
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults,
                             folderAccessRequester: { _, _, _ in .alreadyGranted })
        let origin = model.activePanel(for: .left)
        try await model.finishSMBConnection(for: .left, targetTabID: origin.id,
                                            session: SMBRemoteSession(location: location, mountURL: mount))
        let panel = model.activePanel(for: .left)
        XCTAssertFalse(panel.isRemoteReadOnly)
        XCTAssertEqual(panel.directory.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertEqual(AppModel(userDefaults: defaults).recentSMBServers, ["smb://files.example.test/share"])
    }

    func testConfirmedSMBMountCreatesTabInInitiatingRightPaneAndPreservesOrigin() async throws {
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            folderAccessRequester: { _, _, _ in .alreadyGranted }
        )
        let leftTab = model.activePanel(for: .left)
        let origin = model.activePanel(for: .right)
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let mount = try temporaryDirectory()
        let session = SMBRemoteSession(location: location, mountURL: mount)

        try await model.finishSMBConnection(for: .right, targetTabID: origin.id, session: session)

        let remoteTab = model.activePanel(for: .right)
        try await waitForPanel(remoteTab)
        XCTAssertNotEqual(remoteTab.id, origin.id)
        XCTAssertFalse(remoteTab.isRemoteReadOnly)
        XCTAssertEqual(remoteTab.directory.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertFalse(origin.isRemoteReadOnly)
        XCTAssertEqual(model.tabs(for: .right).count, 2)
        XCTAssertEqual(model.activePanel(for: .left).id, leftTab.id)
    }

    func testSMBFolderPermissionCancellationKeepsMountedTabAndCanRetry() async throws {
        let mount = try temporaryDirectory()
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        var accessResults: [FolderAccessResult] = [.cancelled, .granted(mount)]
        var requestedTargets: [(URL, Bool)] = []
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            folderAccessRequester: { target, _, exact in
                requestedTargets.append((target, exact))
                return accessResults.removeFirst()
            }
        )
        let original = model.activePanel(for: .left)
        let session = SMBRemoteSession(location: location, mountURL: mount)

        try await model.finishSMBConnection(for: .left, targetTabID: original.id, session: session)

        let mountedTab = model.activePanel(for: .left)
        XCTAssertEqual(model.tabs(for: .left).count, 2)
        XCTAssertNotEqual(mountedTab.id, original.id)
        XCTAssertFalse(mountedTab.isRemoteReadOnly)
        XCTAssertEqual(mountedTab.directory.standardizedFileURL, mount.standardizedFileURL)
        try await awaitState(of: mountedTab, description: "cancelled SMB mount permission state") { mountedTab.loadError != nil }
        XCTAssertEqual(mountedTab.loadError, L10n.string("permission.smbAccessRequired"))
        XCTAssertEqual(mountedTab.permissionTarget?.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertTrue(model.showSMBConnectionSheet == false)

        await model.requestAccess(for: mountedTab)
        XCTAssertEqual(requestedTargets.count, 2)
        XCTAssertEqual(requestedTargets[0].0.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertTrue(requestedTargets[0].1)
        XCTAssertFalse(requestedTargets[1].1)
        try await waitForPanel(mountedTab)
        XCTAssertNil(mountedTab.loadError)
        XCTAssertEqual(mountedTab.directory.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertEqual(model.tabs(for: .left).count, 2)
    }

    func testSMBReconnectPermissionCancellationKeepsExistingMountTarget() async throws {
        let mount = try temporaryDirectory()
        var deny = false
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             folderAccessRequester: { _, _, _ in deny ? .cancelled : .alreadyGranted })
        let origin = model.activePanel(for: .left)
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let session = SMBRemoteSession(location: location, mountURL: mount)
        try await model.finishSMBConnection(for: .left, targetTabID: origin.id, session: session)
        let tab = model.activePanel(for: .left)
        deny = true
        try await model.finishSMBConnection(for: .left, targetTabID: origin.id, session: session)
        try await awaitState(of: tab, description: "cancelled SMB reconnect permission state") { tab.loadError != nil }
        XCTAssertEqual(model.activePanel(for: .left).id, tab.id)
        XCTAssertEqual(tab.permissionTarget?.standardizedFileURL, mount.standardizedFileURL)
        XCTAssertEqual(tab.loadError, L10n.string("permission.smbAccessRequired"))
    }

    func testFolderPermissionStoreRequiresExactSelectedMountRoot() throws {
        let root = try temporaryDirectory()
        let mount = root.appendingPathComponent("not-created", isDirectory: true)
        let parent = root.deletingLastPathComponent()
        let defaults = try isolatedTestDefaults().defaults
        var starts = 0
        let store = FolderPermissionStore(
            defaults: defaults,
            startAccessing: { _ in starts += 1; return true },
            stopAccessing: { _ in },
            selectFolder: { _, _ in parent }
        )

        let result = store.requestAccess(for: mount, purpose: nil, requiringExactSelection: true)

        guard case .selectedFolderMustMatchTarget = result else {
            return XCTFail("Expected an exact mounted root selection")
        }
        XCTAssertEqual(starts, 0)
        XCTAssertNil(defaults.data(forKey: "RangeCommander.folderBookmarks.v1"))
    }

    func testReadableExactMountedRootDoesNotRequestPermission() throws {
        let mount = try temporaryDirectory()
        let defaults = try isolatedTestDefaults().defaults
        var selections = 0
        let store = FolderPermissionStore(
            defaults: defaults,
            startAccessing: { _ in XCTFail("A readable unsandboxed path needs no security scope"); return false },
            stopAccessing: { _ in },
            selectFolder: { _, _ in selections += 1; return mount }
        )

        let result = store.requestAccess(for: mount, purpose: nil, requiringExactSelection: true)

        guard case .alreadyGranted = result else {
            return XCTFail("Expected readable exact mount to work without requesting access")
        }
        XCTAssertEqual(selections, 0)
        XCTAssertNil(defaults.data(forKey: "RangeCommander.folderBookmarks.v1"))
    }

    func testReadableExactSMBTargetDoesNotRequestPermission() throws {
        let mount = try temporaryDirectory()
        let defaults = try isolatedTestDefaults().defaults
        var selectionCount = 0
        let store = FolderPermissionStore(
            defaults: defaults,
            startAccessing: { _ in true },
            stopAccessing: { _ in },
            selectFolder: { _, _ in
                selectionCount += 1
                return mount
            }
        )

        let result = store.requestAccess(for: mount, requiringExactSelection: true)

        guard case .alreadyGranted = result else {
            return XCTFail("A readable target must not require an exact share-root grant")
        }
        XCTAssertEqual(selectionCount, 0)
    }

    func testSMBConnectKeepsCapturedPaneAfterUserChangesActiveSelection() async throws {
        let mount = try temporaryDirectory()
        let mountFlow = GatedSMBMountFlow(result: mount)
        let service = SMBConnectionService(mountFlow: mountFlow)
        let model = AppModel(
            previewService: InertPreviewService(),
            smbService: service,
            userDefaults: isolatedSessionDefaults(),
            folderAccessRequester: { _, _, _ in .alreadyGranted }
        )
        let rightOrigin = model.activePanel(for: .right)
        let leftOrigin = model.activePanel(for: .left)
        model.activate(.right)

        model.connectSMB(address: "smb://files.example.test/share")
        await mountFlow.waitUntilStarted()
        model.activate(.left)
        await mountFlow.release()

        try await awaitState(of: model, description: "SMB connect finished") { !model.smbIsConnecting }

        let routedTab = model.tabs(for: .right).first(where: { $0.directory.standardizedFileURL == mount.standardizedFileURL })
        XCTAssertNotNil(routedTab)
        XCTAssertEqual(model.activePanel(for: .right).id, routedTab?.id)
        XCTAssertFalse(rightOrigin.isRemoteReadOnly)
        XCTAssertEqual(model.activePanel(for: .left).id, leftOrigin.id)
    }

    func testRepeatedSMBConnectActivatesExistingTabWithoutAddingAnother() async throws {
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            folderAccessRequester: { _, _, _ in .alreadyGranted }
        )
        let origin = model.activePanel(for: .left)
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let mount = try temporaryDirectory()
        let session = SMBRemoteSession(location: location, mountURL: mount)

        try await model.finishSMBConnection(for: .left, targetTabID: origin.id, session: session)
        let mountedTab = model.activePanel(for: .left)
        model.activateTab(origin, in: .left)
        let nestedLocation = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share/folder")))
        let secondSession = SMBRemoteSession(location: nestedLocation, mountURL: mount)
        try await model.finishSMBConnection(for: .left, targetTabID: origin.id, session: secondSession)

        XCTAssertEqual(model.tabs(for: .left).count, 2)
        XCTAssertEqual(model.activePanel(for: .left).id, mountedTab.id)
    }

    func testUnconfirmedSMBMountDoesNotCreateTab() async throws {
        let model = AppModel(
            previewService: InertPreviewService(),
            smbService: SMBConnectionService(mountFlow: SystemSMBMountFlow(volumes: { [] })),
            userDefaults: isolatedSessionDefaults()
        )
        let origin = model.activePanel(for: .left)
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let session = SMBRemoteSession(location: location, mountURL: nil)

        try await model.finishSMBConnection(for: .left, targetTabID: origin.id, session: session)

        XCTAssertEqual(model.tabs(for: .left).map(\.id), [origin.id])
        XCTAssertFalse(origin.isRemoteReadOnly)
    }

    func testClosingSMBTabDetachesPanelWithoutRemovingMountedVolumeOrChangingSiblingTab() async throws {
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            folderAccessRequester: { _, _, _ in .alreadyGranted }
        )
        let smbTab = model.activePanel(for: .left)
        model.createTab(in: .left)
        let siblingTab = model.activePanel(for: .left)
        let siblingDirectory = try temporaryDirectory()
        siblingTab.navigate(to: siblingDirectory)
        try await waitForPanel(siblingTab)

        let otherPanelTab = model.activePanel(for: .right)
        let otherPanelDirectory = otherPanelTab.directory
        let mountedRoot = try temporaryDirectory()
        let marker = mountedRoot.appendingPathComponent("mounted-content.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: Data("keep".utf8)))
        let location = try RemoteLocation(smbURL: XCTUnwrap(URL(string: "smb://files.example.test/share")))
        let session = SMBRemoteSession(location: location, mountURL: mountedRoot)

        try await model.finishSMBConnection(for: .left, targetTabID: smbTab.id, session: session)
        let mountedTab = model.activePanel(for: .left)
        try await waitForPanel(mountedTab)
        XCTAssertFalse(mountedTab.isRemoteReadOnly)

        model.activateTab(mountedTab, in: .left)
        XCTAssertTrue(model.closeTab(mountedTab, in: .left))

        XCTAssertFalse(mountedTab.isRemoteReadOnly)
        XCTAssertEqual(model.tabs(for: .left).map(\.id), [smbTab.id, siblingTab.id])
        XCTAssertEqual(model.activePanel(for: .left).id, siblingTab.id)
        XCTAssertEqual(siblingTab.directory, siblingDirectory.standardizedFileURL)
        XCTAssertEqual(model.activePanel(for: .right).id, otherPanelTab.id)
        XCTAssertEqual(otherPanelTab.directory, otherPanelDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mountedRoot.path))
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
    }

    func testDisconnectingAnotherFTPTabDoesNotCancelCapturedDownload() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let destination = try temporaryDirectory()
        model.rightPanel.directory = destination
        let location = try RemoteLocation(scheme: .ftps, host: "download.example.test")
        let session = RemoteSession(location: location)
        let downloadBackend = BlockingDownloadFTPBackend()
        let sourceService = FTPConnectionService(backend: downloadBackend)
        let sourceTab = model.activePanel(for: .left)
        sourceTab.attachFTPReadOnly(
            service: sourceService,
            location: location,
            session: session,
            initialEntries: [RemoteEntry(name: "payload.bin", isDirectory: false, size: 1, modified: nil)]
        )
        let selected = try XCTUnwrap(sourceTab.entries.first)
        sourceTab.selection = [selected.id]

        model.copySelection()
        try await downloadBackend.waitUntilStarted()
        XCTAssertFalse(model.closeTab(sourceTab, in: .left))

        model.createTab(in: .left)
        let otherTab = model.activePanel(for: .left)
        otherTab.attachFTPReadOnly(
            service: FTPConnectionService(backend: DisconnectCountingFTPBackend()),
            location: location,
            session: RemoteSession(location: location),
            initialEntries: []
        )
        model.disconnectFTP(from: .left)
        await downloadBackend.releaseDownload()

        try await awaitState(of: model, description: "FTP download mutation finished") { model.mutationState == nil }
        XCTAssertNil(model.mutationState)
        let downloadedTo = await downloadBackend.downloadedTo
        XCTAssertEqual(downloadedTo?.lastPathComponent, "payload.bin")
        XCTAssertEqual(downloadedTo?.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL, destination.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload.bin")), Data([1]))
    }
}
