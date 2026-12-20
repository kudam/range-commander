import Foundation
import XCTest
@testable import RangeCommander

final class FTPConnectionManagerTests: XCTestCase {
    @MainActor
    func testUnavailableLoopbackKeepsDraftAndShowsConnectionDetail() async throws {
        let defaults = try isolatedDefaults()
        let model = FTPConnectionManagerModel(profileStore: FTPProfileStore(defaults: defaults),
                                              preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
                                              credentialStore: FakeFTPProfileCredentialStore())
        fillDraft(model, name: "Loopback", host: "127.0.0.1", password: "test")
        model.draft.port = "1"
        model.draft.protocolKind = .ftps
        let draft = model.draft
        model.connect()
        try await waitForFTPIdle(model)
        XCTAssertTrue(model.statusMessage?.contains("127.0.0.1:1") == true)
        XCTAssertNotNil(model.connectionErrorDetail)
        XCTAssertEqual(model.draft, draft)
        model.cancelConnection()
        XCTAssertEqual(model.draft, draft)
    }

    func testConnectionDraftRejectsPortsOutsideTCPPortRange() {
        var draft = FTPConnectionDraft()
        draft.name = "Work"
        draft.host = "ftp.example.test"
        draft.username = "user"

        for invalidPort in ["0", "65536", "abc"] {
            draft.port = invalidPort
            XCTAssertNil(draft.profile, "Port \(invalidPort) must be rejected")
        }

        draft.port = "65535"
        XCTAssertNotNil(draft.profile)
    }

    @MainActor
    func testManagerCanOpenWhenActivePanelIsAlreadyConnectedByFTP() throws {
        let defaults = try isolatedTestDefaults().defaults

        let model = AppModel(userDefaults: defaults)
        let target = model.activePanel(for: .left)
        let location = try RemoteLocation(scheme: .ftps, host: "connected.example.test")
        let service = FTPConnectionService(backend: ManagerRecordingFTPBackend())
        XCTAssertTrue(model.attachFTPConnection(
            service: service,
            location: location,
            session: RemoteSession(location: location),
            initialEntries: [],
            to: target,
            in: .left
        ))

        model.openFTPManager()

        XCTAssertTrue(model.showFTPManagerSheet)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testProfileStorePersistsOnlyNonSensitiveFields() throws {
        let defaults = try isolatedTestDefaults().defaults

        let store = FTPProfileStore(defaults: defaults)
        let profile = FTPConnectionProfile(
            name: "Produkce",
            host: "secure.example.test",
            port: 990,
            path: "/pub",
            username: "deploy",
            protocolKind: .ftps
        )
        store.save([profile])

        let data = try XCTUnwrap(defaults.data(forKey: FTPProfileStore.storageKey))
        let persisted = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(persisted.contains("secure.example.test"))
        XCTAssertTrue(persisted.contains("deploy"))
        XCTAssertFalse(persisted.contains("super-secret"))
        XCTAssertFalse(persisted.contains("password"))
        XCTAssertEqual(store.load(), [profile])
    }

    @MainActor
    func testManagerLoadsListingAndKeepsPasswordOutOfStoredProfile() async throws {
        let defaults = try isolatedTestDefaults().defaults

        let backend = ManagerRecordingFTPBackend()
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults),
            preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
            credentialStore: FakeFTPProfileCredentialStore(),
            serviceFactory: { options in
                FTPConnectionService(options: options, backend: backend)
            }
        )
        model.draft.name = "Test server"
        model.draft.host = "secure.example.test"
        model.draft.port = "990"
        model.draft.path = "  /pub  "
        model.draft.username = "tester"
        model.draft.password = "super-secret"
        model.draft.protocolKind = .ftps
        XCTAssertTrue(model.saveProfile())
        model.selectProfile(try XCTUnwrap(model.profileStore.load().first))
        model.draft.password = "super-secret"

        model.connect()
        try await waitForFTPIdle(model)

        XCTAssertTrue(model.isConnected)
        XCTAssertEqual(model.currentRemotePath, "/pub")
        XCTAssertEqual(model.listing.map(\.name), ["read me.txt"])
        XCTAssertEqual(model.draft.password, "super-secret")
        XCTAssertTrue(backend.lastOptions?.passiveMode == true)
        let data = try XCTUnwrap(defaults.data(forKey: FTPProfileStore.storageKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("super-secret"))
        model.disconnect()
        try await awaitState(of: model, description: "FTP disconnect") { !model.isConnected }
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(model.draft.password, "super-secret")
    }

    @MainActor
    func testPlainFTPRequiresExplicitConfirmationBeforeConnecting() throws {
        let defaults = try isolatedTestDefaults().defaults

        let backend = ManagerRecordingFTPBackend()
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults),
            credentialStore: FakeFTPProfileCredentialStore(),
            serviceFactory: { options in
                FTPConnectionService(options: options, backend: backend)
            }
        )
        model.draft.name = "Plain"
        model.draft.host = "ftp.example.test"
        model.draft.port = "21"
        model.draft.username = "tester"
        model.draft.password = "secret"
        model.draft.protocolKind = .ftp

        model.connect()

        XCTAssertTrue(model.showInsecureConfirmation)
        XCTAssertFalse(backend.didConnect)
    }

    @MainActor
    func testOpenDirectoryBuildsRootAndNestedPathsWithUTF8Names() async throws {
        let defaults = try isolatedTestDefaults().defaults

        let backend = ManagerRecordingFTPBackend()
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults),
            credentialStore: FakeFTPProfileCredentialStore(),
            serviceFactory: { options in
                FTPConnectionService(options: options, backend: backend)
            }
        )
        model.draft.name = "UTF8 server"
        model.draft.host = "ftp.example.test"
        model.draft.port = "990"
        model.draft.path = "/"
        model.draft.username = "tester"
        model.draft.password = "secret"
        model.draft.protocolKind = .ftps

        model.connect()
        try await waitForFTPIdle(model)
        XCTAssertEqual(backend.listedPaths, ["/"])

        guard let rootEntry = model.listing.first(where: { $0.isDirectory }) else {
            return XCTFail("Expected a root directory entry")
        }
        model.openDirectory(rootEntry)
        try await waitForFTPIdle(model)
        XCTAssertEqual(model.currentRemotePath, "/folder with space")

        guard let nestedEntry = model.listing.first(where: { $0.isDirectory }) else {
            return XCTFail("Expected a nested directory entry")
        }
        model.openDirectory(nestedEntry)
        try await waitForFTPIdle(model)
        XCTAssertEqual(model.currentRemotePath, "/folder with space/nested folder")
        XCTAssertEqual(backend.listedPaths, ["/", "/folder with space", "/folder with space/nested folder"])
    }

    @MainActor
    func testCancellationAndInitialListFailureDisconnectWithoutAttaching() async throws {
        for pauseAt in [GatedFTPBackend.PausePoint.connect, .list, .listFailure] {
            let defaults = try isolatedTestDefaults().defaults
            let backend = GatedFTPBackend(pauseAt: pauseAt)
            let model = FTPConnectionManagerModel(
                profileStore: FTPProfileStore(defaults: defaults),
                credentialStore: FakeFTPProfileCredentialStore(),
                serviceFactory: { options in FTPConnectionService(options: options, backend: backend) }
            )
            let panel = PanelModel(directory: try ownedTemporaryDirectory())
            let originalDirectory = panel.directory
            model.onConnected = { service, location, session, entries in
                panel.attachFTPReadOnly(service: service, location: location, session: session, initialEntries: entries)
            }
            model.draft.name = "Cancel test"
            model.draft.host = "secure.example.test"
            model.draft.port = "990"
            model.draft.path = "/pub"
            model.draft.username = "tester"
            model.draft.password = "secret"
            model.draft.protocolKind = .ftps

            model.connect()
            if pauseAt != .listFailure {
                await backend.waitUntilBlocked()
                model.cancelConnection()
                XCTAssertEqual(model.draft.password, "secret")
                await backend.release()
            }
            try await backend.waitUntilDisconnected()

            let disconnectCount = await backend.disconnectCount
            XCTAssertEqual(disconnectCount, 1, "\(pauseAt) must close the established session")
            XCTAssertFalse(model.isConnected)
            XCTAssertFalse(panel.isRemoteReadOnly)
            XCTAssertEqual(panel.directory, originalDirectory)
        }
    }

    @MainActor
    private func waitForFTPIdle(_ model: FTPConnectionManagerModel) async throws {
        try await awaitState(of: model, description: "FTP operation idle") {
            !model.isConnecting && !model.isLoadingListing
        }
    }

    @MainActor
    func testKeychainOptInIsExplicitProfileScopedAndRestoredWithoutConnecting() throws {
        let defaults = try isolatedDefaults()
        let profileStore = FTPProfileStore(defaults: defaults)
        let preferences = FTPManagerPreferencesStore(defaults: defaults)
        let credentials = FakeFTPProfileCredentialStore()
        let model = FTPConnectionManagerModel(
            profileStore: profileStore,
            preferencesStore: preferences,
            credentialStore: credentials
        )

        fillDraft(model, name: "First", host: "first.example.test", password: "fixture-secret-one")
        XCTAssertFalse(model.draft.savePasswordToKeychain)
        XCTAssertTrue(model.saveProfile())
        let first = try XCTUnwrap(model.profiles.first)
        XCTAssertNil(credentials.values[first.id])

        model.draft.savePasswordToKeychain = true
        XCTAssertTrue(model.saveProfile())
        XCTAssertEqual(credentials.values[first.id], "fixture-secret-one")
        XCTAssertFalse(model.hasUnsavedChanges)

        model.draft.name = "Renamed"
        XCTAssertTrue(model.saveProfile())
        XCTAssertEqual(model.profiles.first?.id, first.id)
        XCTAssertEqual(credentials.values[first.id], "fixture-secret-one")

        model.newProfile()
        fillDraft(model, name: "Second", host: "second.example.test", password: "fixture-secret-two")
        XCTAssertFalse(model.draft.savePasswordToKeychain)
        model.draft.savePasswordToKeychain = true
        XCTAssertTrue(model.saveProfile())
        let second = try XCTUnwrap(model.profiles.first(where: { $0.id != first.id }))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(credentials.values[second.id], "fixture-secret-two")
        XCTAssertEqual(credentials.values[first.id], "fixture-secret-one")

        model.selectProfile(first)
        XCTAssertEqual(model.draft.password, "fixture-secret-one")
        XCTAssertTrue(model.draft.savePasswordToKeychain)
        model.selectProfile(second)
        XCTAssertEqual(model.draft.password, "fixture-secret-two")
        XCTAssertTrue(model.draft.savePasswordToKeychain)

        preferences.saveSelectedProfileID(first.id)
        let restored = FTPConnectionManagerModel(
            profileStore: profileStore,
            preferencesStore: preferences,
            credentialStore: credentials
        )
        restored.sheetDidAppear()
        XCTAssertEqual(restored.selectedProfileID, first.id)
        XCTAssertEqual(restored.draft.password, "fixture-secret-one")
        XCTAssertTrue(restored.draft.savePasswordToKeychain)
        XCTAssertFalse(restored.isConnected)
        let data = try XCTUnwrap(defaults.data(forKey: FTPProfileStore.storageKey))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-secret"))

        restored.draft.savePasswordToKeychain = false
        XCTAssertTrue(restored.saveProfile())
        XCTAssertNil(credentials.values[first.id])
        XCTAssertEqual(credentials.values[second.id], "fixture-secret-two")
    }

    @MainActor
    func testKeychainFailuresKeepCommittedProfileAndCredentialState() throws {
        let defaults = try isolatedDefaults()
        let profileStore = FTPProfileStore(defaults: defaults)
        let credentials = FakeFTPProfileCredentialStore()
        let model = FTPConnectionManagerModel(
            profileStore: profileStore,
            preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
            credentialStore: credentials
        )
        fillDraft(model, name: "Committed", host: "old.example.test", password: "old-fixture-secret")
        model.draft.savePasswordToKeychain = true
        XCTAssertTrue(model.saveProfile())
        let profile = try XCTUnwrap(model.profiles.first)

        model.draft.password = ""
        XCTAssertFalse(model.saveProfile())
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")
        XCTAssertTrue(model.draft.savePasswordToKeychain)

        model.draft.name = "Uncommitted rename"
        model.draft.password = "new-fixture-secret"
        credentials.failNext = .save
        XCTAssertFalse(model.saveProfile())
        XCTAssertEqual(model.profiles.first?.name, "Committed")
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")
        XCTAssertTrue(model.draft.savePasswordToKeychain)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(model.statusMessage, L10n.string("ftp.keychain.error"))

        credentials.failNext = .delete
        model.draft.savePasswordToKeychain = false
        XCTAssertFalse(model.saveProfile())
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")
        XCTAssertTrue(model.draft.savePasswordToKeychain)

        credentials.failNext = .load
        model.selectProfile(profile)
        XCTAssertEqual(model.draft.password, "old-fixture-secret")
        XCTAssertTrue(model.draft.savePasswordToKeychain)
        model.draft.savePasswordToKeychain = false
        XCTAssertFalse(model.saveProfile())
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")
        model.connect()
        XCTAssertFalse(model.isConnecting)
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")

        credentials.failNext = .delete
        model.deleteSelectedProfile()
        XCTAssertEqual(model.profiles.count, 1)
        XCTAssertEqual(model.selectedProfileID, profile.id)
        XCTAssertEqual(credentials.values[profile.id], "old-fixture-secret")
        model.deleteSelectedProfile()
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertNil(credentials.values[profile.id])

        let loadDefaults = try isolatedDefaults()
        let loadProfileStore = FTPProfileStore(defaults: loadDefaults)
        let savedProfile = FTPConnectionProfile(name: "Load", host: "load.example.test", port: 990, path: "/", username: "user", protocolKind: .ftps)
        loadProfileStore.save([savedProfile])
        FTPManagerPreferencesStore(defaults: loadDefaults).saveSelectedProfileID(savedProfile.id)
        let failingLoadStore = FakeFTPProfileCredentialStore()
        failingLoadStore.values[savedProfile.id] = "startup-fixture-secret"
        failingLoadStore.failNext = .load
        let restored = FTPConnectionManagerModel(
            profileStore: loadProfileStore,
            preferencesStore: FTPManagerPreferencesStore(defaults: loadDefaults),
            credentialStore: failingLoadStore
        )
        restored.sheetDidAppear()
        XCTAssertTrue(restored.draft.password.isEmpty)
        XCTAssertTrue(restored.draft.savePasswordToKeychain)
        XCTAssertEqual(restored.statusMessage, L10n.string("ftp.keychain.error"))
        XCTAssertFalse(restored.isConnected)
        XCTAssertFalse(restored.saveProfile())
        restored.connect()
        XCTAssertFalse(restored.isConnecting)
        XCTAssertEqual(failingLoadStore.values[savedProfile.id], "startup-fixture-secret")
        restored.selectProfile(savedProfile)
        XCTAssertEqual(restored.draft.password, "startup-fixture-secret")
        XCTAssertTrue(restored.draft.savePasswordToKeychain)
        XCTAssertTrue(restored.saveProfile())
        XCTAssertEqual(failingLoadStore.values[savedProfile.id], "startup-fixture-secret")

        let addDefaults = try isolatedDefaults()
        let failingAddStore = FakeFTPProfileCredentialStore()
        failingAddStore.failNext = .save
        let newProfileModel = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: addDefaults),
            preferencesStore: FTPManagerPreferencesStore(defaults: addDefaults),
            credentialStore: failingAddStore
        )
        fillDraft(newProfileModel, name: "New", host: "new.example.test", password: "new-fixture-secret")
        newProfileModel.draft.savePasswordToKeychain = true
        XCTAssertFalse(newProfileModel.saveProfile())
        XCTAssertTrue(newProfileModel.profiles.isEmpty)
        XCTAssertFalse(newProfileModel.draft.savePasswordToKeychain)
        XCTAssertTrue(failingAddStore.values.isEmpty)
    }

    @MainActor
    func testDeletingAnotherProfilePreservesCurrentDraftOnSuccessAndFailure() throws {
        let defaults = try isolatedDefaults()
        let credentials = FakeFTPProfileCredentialStore()
        let preferences = FTPManagerPreferencesStore(defaults: defaults)
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults),
            preferencesStore: preferences,
            credentialStore: credentials
        )

        fillDraft(model, name: "Profile A", host: "a.example.test", password: "saved-a-secret")
        model.draft.savePasswordToKeychain = true
        XCTAssertTrue(model.saveProfile())
        let profileA = try XCTUnwrap(model.profiles.first)

        model.newProfile()
        fillDraft(model, name: "Profile B", host: "b.example.test", password: "saved-b-secret")
        model.draft.savePasswordToKeychain = true
        XCTAssertTrue(model.saveProfile())
        let profileB = try XCTUnwrap(model.profiles.first(where: { $0.id != profileA.id }))

        model.selectProfile(profileA)
        model.draft.name = "Profile A draft name"
        model.draft.path = "/unsaved/path"
        model.draft.password = "unsaved-a-secret"
        let editedDraft = model.draft

        credentials.failNext = .delete
        model.deleteProfile(profileB.id)
        XCTAssertEqual(model.profiles.map(\.id), [profileA.id, profileB.id])
        XCTAssertEqual(model.selectedProfileID, profileA.id)
        XCTAssertEqual(model.draft, editedDraft)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(credentials.values[profileA.id], "saved-a-secret")
        XCTAssertEqual(credentials.values[profileB.id], "saved-b-secret")
        XCTAssertEqual(model.statusMessage, L10n.string("ftp.keychain.error"))

        model.deleteProfile(profileB.id)
        XCTAssertEqual(model.profiles.map(\.id), [profileA.id])
        XCTAssertEqual(model.selectedProfileID, profileA.id)
        XCTAssertEqual(preferences.loadSelectedProfileID(), profileA.id)
        XCTAssertEqual(model.draft, editedDraft)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(credentials.values[profileA.id], "saved-a-secret")
        XCTAssertNil(credentials.values[profileB.id])
    }

    @MainActor
    func testEmptyOptInPasswordAndDisconnectNeverPersistOrClearDraft() throws {
        let defaults = try isolatedDefaults()
        let credentials = FakeFTPProfileCredentialStore()
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults),
            preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
            credentialStore: credentials
        )
        fillDraft(model, name: "Empty", host: "empty.example.test", password: "")
        model.draft.savePasswordToKeychain = true
        XCTAssertFalse(model.saveProfile())
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertFalse(model.draft.savePasswordToKeychain)
        XCTAssertTrue(credentials.values.isEmpty)

        fillDraft(model, name: "Transient", host: "transient.example.test", password: "transient-fixture-secret")
        model.cancelConnection()
        XCTAssertEqual(model.draft.password, "transient-fixture-secret")
        XCTAssertTrue(credentials.values.isEmpty)
        let data = defaults.data(forKey: FTPProfileStore.storageKey)
        XCTAssertFalse(data.map { String(decoding: $0, as: UTF8.self).contains("transient-fixture-secret") } ?? false)
    }

    @MainActor
    func testSavedPasswordIsReadOnlyWhileTheSheetIsOpen() throws {
        let defaults = try isolatedDefaults()
        let profile = FTPConnectionProfile(name: "Saved", host: "saved.example.test", port: 990, path: "/", username: "user", protocolKind: .ftps)
        FTPProfileStore(defaults: defaults).save([profile])
        FTPManagerPreferencesStore(defaults: defaults).saveSelectedProfileID(profile.id)
        let credentials = FakeFTPProfileCredentialStore()
        credentials.values[profile.id] = "saved-fixture-secret"

        let app = AppModel(userDefaults: defaults, ftpCredentials: credentials)
        let manager = app.ftpManager
        XCTAssertEqual(credentials.readCount, 0, "Launching must not read the Keychain")
        XCTAssertEqual(manager.selectedProfileID, profile.id)
        XCTAssertEqual(manager.draft.host, profile.host)
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertFalse(manager.hasUnsavedChanges)

        manager.sheetDidAppear()
        XCTAssertEqual(credentials.readCount, 1)
        XCTAssertTrue(manager.draft.password == "saved-fixture-secret")
        XCTAssertTrue(manager.draft.savePasswordToKeychain)
        XCTAssertFalse(manager.hasUnsavedChanges)

        // An unsaved edit survives closing; only the secrets go.
        manager.draft.name = "Unsaved name"
        manager.sheetDidDisappear()
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertEqual(manager.draft.name, "Unsaved name")
        XCTAssertTrue(manager.hasUnsavedChanges)
        manager.draft.name = profile.name
        XCTAssertFalse(manager.hasUnsavedChanges, "The committed draft must not keep the password either")

        manager.sheetDidAppear()
        XCTAssertEqual(credentials.readCount, 2)
        XCTAssertTrue(manager.draft.password == "saved-fixture-secret")
        XCTAssertFalse(manager.hasUnsavedChanges)
        manager.sheetDidAppear()
        XCTAssertEqual(credentials.readCount, 2, "An open sheet keeps the password it already read")

        // A failed read after closing cannot fall back to a remembered password.
        manager.sheetDidDisappear()
        credentials.failNext = .load
        manager.sheetDidAppear()
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertTrue(manager.draft.savePasswordToKeychain)
        XCTAssertEqual(manager.statusMessage, L10n.string("ftp.keychain.error"))
        XCTAssertFalse(manager.saveProfile())
        manager.selectProfile(profile)
        XCTAssertTrue(manager.draft.password == "saved-fixture-secret")
        XCTAssertNil(manager.statusMessage)
        manager.sheetDidDisappear()
        XCTAssertTrue(manager.draft.password.isEmpty)
        XCTAssertTrue(credentials.values[profile.id] == "saved-fixture-secret")
    }

    @MainActor
    private func isolatedDefaults() throws -> UserDefaults {
        let defaults = try isolatedTestDefaults().defaults
        return defaults
    }

    @MainActor
    private func fillDraft(_ model: FTPConnectionManagerModel, name: String, host: String, password: String) {
        model.draft.name = name
        model.draft.host = host
        model.draft.port = "990"
        model.draft.path = "/"
        model.draft.username = "test-user"
        model.draft.password = password
    }
}

@MainActor
final class FakeFTPProfileCredentialStore: FTPProfileCredentialStore {
    enum Operation: Equatable { case load, save, delete }
    enum Failure: Error { case injected }

    var values: [UUID: String] = [:]
    var failNext: Operation?
    private(set) var readCount = 0

    func password(for profileID: UUID) throws -> String? {
        readCount += 1
        try consumeFailure(.load)
        return values[profileID]
    }

    func save(password: String, for profileID: UUID) throws {
        try consumeFailure(.save)
        values[profileID] = password
    }

    func deletePassword(for profileID: UUID) throws {
        try consumeFailure(.delete)
        values.removeValue(forKey: profileID)
    }

    private func consumeFailure(_ operation: Operation) throws {
        guard failNext == operation else { return }
        self.failNext = nil
        throw Failure.injected
    }
}

private actor GatedFTPBackend: FTPTransportBackend {
    enum PausePoint: String, Sendable { case connect, list, listFailure }

    let pauseAt: PausePoint
    private var blockedOperation: CheckedContinuation<Void, Never>?
    private var blockedWaiter: CheckedContinuation<Void, Never>?
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var disconnectCount = 0

    init(pauseAt: PausePoint) { self.pauseAt = pauseAt }

    func waitUntilBlocked() async {
        if blockedOperation != nil { return }
        await withCheckedContinuation { blockedWaiter = $0 }
    }

    func release() {
        blockedOperation?.resume()
        blockedOperation = nil
    }

    private func pause() async {
        await withCheckedContinuation { continuation in
            blockedOperation = continuation
            blockedWaiter?.resume()
            blockedWaiter = nil
        }
    }

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        if pauseAt == .connect { await pause() }
        return RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        if pauseAt == .list { await pause() }
        if pauseAt == .listFailure { throw FTPConnectionError.directoryListingFailed }
        return []
    }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        TransferResult(destination: localURL, byteCount: 0)
    }

    func disconnect(_ session: RemoteSession) async {
        disconnectCount += 1
        for waiter in disconnectWaiters { waiter.resume() }
        disconnectWaiters.removeAll()
    }

    func waitUntilDisconnected(timeout: TimeInterval = 5) async throws {
        if disconnectCount > 0 { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitDisconnectSignal()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw SFTPConnectionError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func awaitDisconnectSignal() async {
        if disconnectCount > 0 { return }
        await withCheckedContinuation { continuation in
            if disconnectCount > 0 { continuation.resume(); return }
            disconnectWaiters.append(continuation)
        }
    }
}

private final class ManagerRecordingFTPBackend: FTPTransportBackend, @unchecked Sendable {
    var didConnect = false
    var lastOptions: FTPConnectionOptions?
    var listedPaths: [String] = []

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        didConnect = true
        lastOptions = options
        return RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        listedPaths.append(directory.path)
        switch directory.path {
        case "/":
            return [RemoteEntry(name: "folder with space", isDirectory: true, size: nil, modified: nil)]
        case "/folder with space":
            return [RemoteEntry(name: "nested folder", isDirectory: true, size: nil, modified: nil)]
        default:
            return [RemoteEntry(name: "read me.txt", isDirectory: false, size: 7, modified: nil)]
        }
    }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        TransferResult(destination: localURL, byteCount: 0)
    }

    func disconnect(_ session: RemoteSession) async {}
}
