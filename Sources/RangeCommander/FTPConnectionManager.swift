import Foundation
import Security
import SwiftUI

@MainActor
protocol FTPProfileCredentialStore {
    func password(for profileID: UUID) throws -> String?
    func save(password: String, for profileID: UUID) throws
    func deletePassword(for profileID: UUID) throws
}

struct KeychainFTPProfileCredentialStore: FTPProfileCredentialStore {
    static let service = "com.rangecommander.ftp-profile-password" + (Bundle.main.bundleIdentifier == "com.milan.RangeCommander.debug" ? ".debug" : "")

    func password(for profileID: UUID) throws -> String? {
        var query = Self.identityQuery(for: profileID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else {
            throw FTPProfileCredentialError.operationFailed
        }
        return password
    }

    func save(password: String, for profileID: UUID) throws {
        let data = Data(password.utf8)
        let query = Self.identityQuery(for: profileID)
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw FTPProfileCredentialError.operationFailed
        }

        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess { return }
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if retryStatus == errSecSuccess { return }
        }
        throw FTPProfileCredentialError.operationFailed
    }

    func deletePassword(for profileID: UUID) throws {
        let status = SecItemDelete(Self.identityQuery(for: profileID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw FTPProfileCredentialError.operationFailed
        }
    }

    private static func identityQuery(for profileID: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID.uuidString
        ]
    }
}

private enum FTPProfileCredentialError: LocalizedError {
    case operationFailed

    var errorDescription: String? { L10n.string("ftp.keychain.error") }
}

struct FTPConnectionProfile: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var path: String
    var username: String
    var protocolKind: RemoteProtocol

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int,
        path: String,
        username: String,
        protocolKind: RemoteProtocol
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.path = path
        self.username = username
        self.protocolKind = protocolKind
    }
}

struct FTPConnectionDraft: Equatable, Sendable {
    var id: UUID?
    var name = ""
    var host = ""
    var port = "21"
    var path = "/"
    var username = ""
    var password = ""
    var savePasswordToKeychain = false
    var protocolKind: RemoteProtocol = .ftps
    var passiveMode = true

    init(profile: FTPConnectionProfile? = nil, passiveMode: Bool = true) {
        self.passiveMode = passiveMode
        guard let profile else { return }
        id = profile.id
        name = profile.name
        host = profile.host
        port = String(profile.port)
        path = profile.path
        username = profile.username
        protocolKind = profile.protocolKind
    }

    var profile: FTPConnectionProfile? {
        guard let portValue = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(portValue),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return FTPConnectionProfile(
            id: id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: portValue,
            path: path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : path,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            protocolKind: protocolKind
        )
    }
}

struct FTPProfileStore {
    static let storageKey = "RangeCommander.ftpProfiles"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [FTPConnectionProfile] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let profiles = try? JSONDecoder().decode([FTPConnectionProfile].self, from: data) else {
            return []
        }
        return profiles
    }

    func save(_ profiles: [FTPConnectionProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

struct FTPManagerPreferencesStore {
    static let selectedProfileKey = "RangeCommander.ftpManager.selectedProfileID"
    static let passiveModeKey = "RangeCommander.ftpManager.passiveMode"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func loadSelectedProfileID() -> UUID? {
        guard let value = defaults.string(forKey: Self.selectedProfileKey) else { return nil }
        return UUID(uuidString: value)
    }

    func saveSelectedProfileID(_ id: UUID?) {
        if let id {
            defaults.set(id.uuidString, forKey: Self.selectedProfileKey)
        } else {
            defaults.removeObject(forKey: Self.selectedProfileKey)
        }
    }

    func loadPassiveMode() -> Bool {
        defaults.object(forKey: Self.passiveModeKey) as? Bool ?? true
    }

    func savePassiveMode(_ isEnabled: Bool) {
        defaults.set(isEnabled, forKey: Self.passiveModeKey)
    }
}

@MainActor
final class FTPConnectionManagerModel: ObservableObject {
    private enum CredentialSnapshot {
        case absent
        case present(String)
    }

    @Published private(set) var profiles: [FTPConnectionProfile]
    @Published var selectedProfileID: UUID? {
        didSet {
            guard let selectedProfileID,
                  profiles.contains(where: { $0.id == selectedProfileID }) else { return }
            preferencesStore.saveSelectedProfileID(selectedProfileID)
        }
    }
    @Published var draft = FTPConnectionDraft() {
        didSet {
            if oldValue.passiveMode != draft.passiveMode {
                preferencesStore.savePassiveMode(draft.passiveMode)
            }
        }
    }
    @Published private(set) var listing: [RemoteEntry] = []
    @Published var selectedEntryID: String?
    @Published private(set) var currentRemotePath = "/"
    @Published private(set) var statusMessage: String?
    @Published private(set) var connectionErrorDetail: String?
    var hasUnsavedChanges: Bool {
        var profileDraft = draft
        profileDraft.passiveMode = committedDraft.passiveMode
        return profileDraft != committedDraft
    }
    @Published private(set) var isConnecting = false
    @Published private(set) var isLoadingListing = false
    @Published private(set) var isDownloading = false
    /// Where a download left a file that could not be safely removed, even after a cancellation.
    @Published private(set) var incompleteDownloadMessage: String?
    @Published private(set) var connectedLocation: RemoteLocation?
    @Published private(set) var connectedSession: RemoteSession?
    @Published var showInsecureConfirmation = false
    @Published var targetPanelLabel: String?
    var onConnected: ((FTPConnectionService, RemoteLocation, RemoteSession, RemoteListing) -> Void)?

    let profileStore: FTPProfileStore
    let preferencesStore: FTPManagerPreferencesStore
    private let credentialStore: any FTPProfileCredentialStore
    private var committedDraft = FTPConnectionDraft()
    private var credentialSnapshots: [UUID: CredentialSnapshot] = [:]
    private var credentialReadFailureProfileID: UUID?
    /// Whether the drafts hold the selected profile's saved credential state. The
    /// Keychain is read only while the sheet is open, never at launch.
    private var credentialsLoaded = false
    private let serviceFactory: @Sendable (FTPConnectionOptions) -> FTPConnectionService
    private var service: FTPConnectionService?
    private var operationTask: Task<Void, Never>?

    init(
        profileStore: FTPProfileStore = FTPProfileStore(),
        preferencesStore: FTPManagerPreferencesStore = FTPManagerPreferencesStore(),
        credentialStore: (any FTPProfileCredentialStore)? = nil,
        serviceFactory: @escaping @Sendable (FTPConnectionOptions) -> FTPConnectionService = { options in
            FTPConnectionService(options: options, backend: LibcurlFTPTransportBackend(quarantine: .native))
        }
    ) {
        self.profileStore = profileStore
        self.preferencesStore = preferencesStore
        self.credentialStore = credentialStore ?? KeychainFTPProfileCredentialStore()
        self.serviceFactory = serviceFactory
        let loadedProfiles = profileStore.load()
        profiles = loadedProfiles
        let savedSelection = preferencesStore.loadSelectedProfileID()
        let selectedProfile = loadedProfiles.first { $0.id == savedSelection } ?? loadedProfiles.first
        selectedProfileID = selectedProfile?.id
        let initialDraft = FTPConnectionDraft(profile: selectedProfile, passiveMode: preferencesStore.loadPassiveMode())
        draft = initialDraft
        committedDraft = initialDraft
        if selectedProfile?.id != savedSelection {
            preferencesStore.saveSelectedProfileID(selectedProfile?.id)
        }
    }

    deinit {
        operationTask?.cancel()
    }

    var selectedEntry: RemoteEntry? {
        listing.first { $0.id == selectedEntryID }
    }

    var isConnected: Bool { connectedSession != nil }

    var connectionLabel: String? {
        guard let location = connectedLocation else { return nil }
        return "\(location.scheme.rawValue.uppercased()) · \(location.host):\(location.port)"
    }

    func selectProfile(_ profile: FTPConnectionProfile) {
        selectedProfileID = profile.id
        var selectedDraft = FTPConnectionDraft(profile: profile, passiveMode: preferencesStore.loadPassiveMode())
        readCredentials(for: profile.id, into: &selectedDraft)
        draft = selectedDraft
        committedDraft = selectedDraft
        credentialsLoaded = true
    }

    private func readCredentials(for profileID: UUID, into draft: inout FTPConnectionDraft) {
        do {
            if let password = try credentialStore.password(for: profileID) {
                credentialSnapshots[profileID] = .present(password)
                draft.password = password
                draft.savePasswordToKeychain = true
            } else {
                credentialSnapshots[profileID] = .absent
                draft.savePasswordToKeychain = false
            }
            credentialReadFailureProfileID = nil
            statusMessage = nil
        } catch {
            statusMessage = L10n.string("ftp.keychain.error")
            credentialReadFailureProfileID = profileID
            restoreLastKnownCredentialState(for: profileID, into: &draft)
        }
    }

    func newProfile() {
        selectedProfileID = nil
        draft = FTPConnectionDraft(passiveMode: preferencesStore.loadPassiveMode())
        committedDraft = draft
        credentialsLoaded = true
        credentialReadFailureProfileID = nil
        statusMessage = nil
    }

    func saveProfile() -> Bool {
        guard let profile = draft.profile else {
            statusMessage = L10n.string("ftp.profile.invalid")
            return false
        }
        guard credentialReadFailureProfileID != profile.id else {
            statusMessage = L10n.string("ftp.keychain.error")
            return false
        }
        if draft.savePasswordToKeychain && draft.password.isEmpty {
            statusMessage = L10n.string("ftp.keychain.passwordRequired")
            draft.savePasswordToKeychain = committedDraft.savePasswordToKeychain
            return false
        }
        do {
            if draft.savePasswordToKeychain {
                try credentialStore.save(password: draft.password, for: profile.id)
                credentialSnapshots[profile.id] = .present(draft.password)
            } else {
                try credentialStore.deletePassword(for: profile.id)
                credentialSnapshots[profile.id] = .absent
            }
        } catch {
            statusMessage = L10n.string("ftp.keychain.error")
            draft.savePasswordToKeychain = committedDraft.savePasswordToKeychain
            return false
        }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        selectedProfileID = profile.id
        draft.id = profile.id
        profileStore.save(profiles)
        committedDraft = draft
        credentialsLoaded = true
        statusMessage = nil
        return true
    }

    func deleteSelectedProfile() {
        guard let selectedProfileID else { return }
        deleteProfile(selectedProfileID)
    }

    func deleteProfile(_ profileID: UUID) {
        guard profiles.contains(where: { $0.id == profileID }) else { return }
        do {
            try credentialStore.deletePassword(for: profileID)
        } catch {
            statusMessage = L10n.string("ftp.keychain.error")
            return
        }
        credentialSnapshots.removeValue(forKey: profileID)
        if credentialReadFailureProfileID == profileID { credentialReadFailureProfileID = nil }
        profiles.removeAll { $0.id == profileID }
        profileStore.save(profiles)
        if selectedProfileID == profileID {
            if let next = profiles.first {
                selectProfile(next)
            } else {
                newProfile()
                preferencesStore.saveSelectedProfileID(nil)
            }
        } else if credentialReadFailureProfileID != selectedProfileID {
            statusMessage = nil
        }
    }

    func connect() {
        guard let profile = draft.profile else {
            statusMessage = L10n.string("ftp.profile.invalid")
            return
        }
        guard credentialReadFailureProfileID != profile.id else {
            statusMessage = L10n.string("ftp.keychain.error")
            return
        }
        guard !draft.password.isEmpty else {
            statusMessage = L10n.string("ftp.password.required")
            return
        }
        if draft.protocolKind == .ftp {
            showInsecureConfirmation = true
            return
        }
        startConnection(profile: profile, allowInsecureFTP: false)
    }

    func setTargetPanel(_ label: String) { targetPanelLabel = label }

    /// Called when the connection sheet appears: reads the selected profile's saved
    /// password, keeping any unsaved edits of its other fields.
    func sheetDidAppear() {
        guard let selectedProfileID else {
            if let first = profiles.first { selectProfile(first) }
            return
        }
        guard !credentialsLoaded, draft.id == selectedProfileID,
              profiles.contains(where: { $0.id == selectedProfileID }) else { return }
        let committedOptIn = committedDraft.savePasswordToKeychain
        var loaded = committedDraft
        readCredentials(for: selectedProfileID, into: &loaded)
        if draft.password.isEmpty { draft.password = loaded.password }
        if draft.savePasswordToKeychain == committedOptIn { draft.savePasswordToKeychain = loaded.savePasswordToKeychain }
        committedDraft = loaded
        credentialsLoaded = true
    }

    /// Called when the connection sheet closes: cancels a pending connection and
    /// forgets every password. An attached panel keeps its own session credentials.
    func sheetDidDisappear() {
        cancelConnection()
        draft.password = ""
        committedDraft.password = ""
        credentialSnapshots.removeAll()
        credentialsLoaded = false
    }

    func cancelConnection() {
        operationTask?.cancel()
        operationTask = nil
        if let connectedSession, let service {
            Task { await service.disconnect(connectedSession) }
        }
        service = nil
        connectedLocation = nil
        connectedSession = nil
        listing = []
        selectedEntryID = nil
        currentRemotePath = "/"
        isConnecting = false
        isLoadingListing = false
        showInsecureConfirmation = false
        statusMessage = nil
        connectionErrorDetail = nil
    }

    func confirmInsecureConnection() {
        showInsecureConfirmation = false
        guard let profile = draft.profile, !draft.password.isEmpty else {
            statusMessage = L10n.string("ftp.password.required")
            return
        }
        guard credentialReadFailureProfileID != profile.id else {
            statusMessage = L10n.string("ftp.keychain.error")
            return
        }
        startConnection(profile: profile, allowInsecureFTP: true)
    }

    private func restoreLastKnownCredentialState(for profileID: UUID, into draft: inout FTPConnectionDraft) {
        switch credentialSnapshots[profileID] {
        case .present(let password):
            draft.password = password
            draft.savePasswordToKeychain = true
        case .absent:
            draft.savePasswordToKeychain = false
        case nil:
            // Unknown must look opt-in to avoid implying that an unreadable secret is absent.
            draft.savePasswordToKeychain = true
        }
    }

    func refreshListing() {
        guard connectedSession != nil else { return }
        loadListing()
    }

    func openDirectory(_ entry: RemoteEntry) {
        guard entry.isDirectory, let location = connectedLocation else { return }
        let nextPath = currentRemotePath == "/"
            ? "/\(entry.name)"
            : "\(currentRemotePath)/\(entry.name)"
        loadListing(path: nextPath, location: location)
    }

    func disconnect() {
        operationTask?.cancel()
        guard let session = connectedSession, let service else {
            clearConnection()
            return
        }
        operationTask = Task { [weak self] in
            await service.disconnect(session)
            guard let self, !Task.isCancelled else { return }
            clearConnection()
        }
    }

    func downloadSelected(to localDirectory: URL, completion: @escaping @MainActor () -> Void) {
        guard let entry = selectedEntry, !entry.isDirectory,
              let session = connectedSession,
              let location = connectedLocation,
              let service else { return }
        isDownloading = true
        statusMessage = nil
        incompleteDownloadMessage = nil
        let remotePath = currentRemotePath == "/"
            ? "/\(entry.name)"
            : "\(currentRemotePath)/\(entry.name)"
        operationTask?.cancel()
        operationTask = Task { [weak self] in
            do {
                let remoteURL = try RemoteURL(location: location, path: remotePath)
                let destination = localDirectory.appendingPathComponent(entry.name)
                let result = try await service.download(remoteURL, session: session, to: destination)
                guard let self, !Task.isCancelled else { return }
                isDownloading = false
                statusMessage = L10n.string("ftp.download.completed", result.destination.lastPathComponent)
                completion()
            } catch {
                if error is LocalCopyExecutionFailure { self?.incompleteDownloadMessage = error.localizedDescription }
                guard let self, !Task.isCancelled else { return }
                isDownloading = false
                statusMessage = error.localizedDescription
            }
        }
    }

    private func startConnection(profile: FTPConnectionProfile, allowInsecureFTP: Bool) {
        operationTask?.cancel()
        isConnecting = true
        isLoadingListing = true
        connectionErrorDetail = nil
        statusMessage = L10n.string("connection.connecting.endpoint", profile.host, String(profile.port))
        let options = FTPConnectionOptions(
            passiveMode: draft.passiveMode,
            allowInsecureFTP: allowInsecureFTP
        )
        let service = serviceFactory(options)
        self.service = service
        let password = draft.password
        operationTask = Task { [weak self] in
            var establishedSession: RemoteSession?
            do {
                let location = try RemoteLocation(
                    scheme: profile.protocolKind,
                    host: profile.host,
                    port: profile.port,
                    path: profile.path.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                let session = try await service.connect(
                    to: location,
                    credentials: SessionCredentials(username: profile.username, password: password)
                )
                establishedSession = session
                try Task.checkCancellation()
                guard let self else {
                    await service.disconnect(session)
                    return
                }
                let rootURL = try RemoteURL(location: location, path: location.path)
                let initialEntries = try await service.listing(rootURL, session: session)
                try Task.checkCancellation()
                self.connectedLocation = location
                self.connectedSession = session
                self.currentRemotePath = location.path
                self.listing = initialEntries.entries
                self.selectedEntryID = nil
                self.isLoadingListing = false
                self.isConnecting = false
                self.statusMessage = nil
                if let onConnected = self.onConnected {
                    onConnected(service, location, session, initialEntries)
                    self.service = nil
                    self.connectedLocation = nil
                    self.connectedSession = nil
                    self.listing = []
                    self.selectedEntryID = nil
                    self.currentRemotePath = "/"
                }
            } catch {
                if let establishedSession { await service.disconnect(establishedSession) }
                guard let self, !Task.isCancelled else { return }
                isConnecting = false
                isLoadingListing = false
                if case let .transportFailed(code) = error as? FTPConnectionError {
                    connectionErrorDetail = L10n.string("ftp.error.transport", code)
                } else {
                    connectionErrorDetail = error.localizedDescription
                }
                if (error as? FTPConnectionError) == .transportFailed(60) {
                    statusMessage = L10n.string("connection.certificate.endpoint", profile.host, String(profile.port))
                } else {
                    statusMessage = L10n.string("connection.failed.endpoint", profile.host, String(profile.port))
                }
            }
        }
    }

    private func loadListing(path: String? = nil, location: RemoteLocation? = nil) {
        guard let session = connectedSession,
              let location = location ?? connectedLocation,
              let service else { return }
        let targetPath = path ?? currentRemotePath
        operationTask?.cancel()
        isLoadingListing = true
        statusMessage = nil
        operationTask = Task { [weak self] in
            do {
                let remoteURL = try RemoteURL(location: location, path: targetPath)
                let entries = try await service.listing(remoteURL, session: session).entries
                guard let self, !Task.isCancelled else { return }
                currentRemotePath = targetPath
                listing = entries
                selectedEntryID = nil
                isLoadingListing = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                isLoadingListing = false
                statusMessage = error.localizedDescription
            }
        }
    }

    private func clearConnection() {
        service = nil
        connectedLocation = nil
        connectedSession = nil
        listing = []
        selectedEntryID = nil
        currentRemotePath = "/"
        isConnecting = false
        isLoadingListing = false
        isDownloading = false
        statusMessage = L10n.string("ftp.status.disconnected")
    }
}

private enum FTPProfileField: Hashable {
    case name, host, port, path, username, password
}

struct FTPConnectionManagerView: View {
    var panelLocation: RemoteLocation? = nil
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedProfileField: FTPProfileField?
    @State private var profilePendingDeletion: FTPConnectionProfile?
    @State private var attemptedSave = false
    @State private var attemptedConnect = false
    @ObservedObject var model: FTPConnectionManagerModel
    let localDestination: () -> URL
    let onDownloaded: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.string("ftp.manager.title"))
                    .font(.title2)
                    .bold()
                Spacer()
                if let targetPanelLabel = model.targetPanelLabel {
                    Text(L10n.string("ftp.targetPanel", targetPanelLabel))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let connectionLabel = model.connectionLabel {
                    let isSecure = model.connectedLocation?.scheme == .ftps
                    Label(connectionLabel, systemImage: isSecure ? "lock.fill" : "exclamationmark.triangle")
                        .foregroundStyle(isSecure ? Color.secondary : Color.orange)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 16)

            // A native split view can overflow its proposed sheet height.
            // Keep the fixed-width sidebar in SwiftUI's layout with the header.
            HStack(alignment: .top, spacing: 0) {
                profileList
                    .frame(minWidth: 210, idealWidth: 230, maxWidth: 260)
                Divider()
                connectionDetail
                    .frame(minWidth: 560)
            }
            .frame(maxHeight: .infinity)

            Divider().padding(.top, 12)
            HStack {
                if let location = panelLocation {
                    Text(L10n.string("connection.connected.endpoint", location.host, String(location.port)))
                        .foregroundStyle(.secondary)
                }
                if let detail = model.connectionErrorDetail, !model.isConnecting {
                    DisclosureGroup(L10n.string("connection.technicalDetails")) { Text(detail).textSelection(.enabled) }
                        .frame(maxWidth: 240)
                }
                if let message = model.incompleteDownloadMessage {
                    Text(message).textSelection(.enabled)
                }
                if let statusMessage = model.statusMessage {
                    if !hasInlineValidationIssue {
                        Text(statusMessage)
                        .foregroundStyle(statusMessage == L10n.string("ftp.status.disconnected") ? .secondary : .primary)
                        .lineLimit(2)
                    }
                }
                if model.hasUnsavedChanges {
                    Text(L10n.string("ftp.profile.unsavedChanges"))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Spacer()
                Button(L10n.string("dialog.close")) { dismiss() }
            }
            .padding(.top, 10)
        }
        .padding(20)
        .frame(minWidth: 900, minHeight: 570)
        .secondaryScreenStyle()
        .confirmationDialog(
            L10n.string("ftp.insecure.title"),
            isPresented: $model.showInsecureConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.string("ftp.insecure.connect"), role: .destructive) {
                model.confirmInsecureConnection()
            }
            Button(L10n.string("dialog.cancel"), role: .cancel) { }
        } message: {
            Text(L10n.string("ftp.insecure.message"))
        }
        .confirmationDialog(
            L10n.string("ftp.profile.delete.confirmTitle"),
            isPresented: Binding(
                get: { profilePendingDeletion != nil },
                set: { if !$0 { profilePendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let profilePendingDeletion {
                Button(L10n.string("ftp.profile.delete"), role: .destructive) {
                    model.deleteProfile(profilePendingDeletion.id)
                    self.profilePendingDeletion = nil
                }
                Button(L10n.string("dialog.cancel"), role: .cancel) {
                    self.profilePendingDeletion = nil
                }
            }
        } message: {
            if let profilePendingDeletion {
                Text(L10n.string("ftp.profile.delete.confirmMessage", profilePendingDeletion.name))
            }
        }
        .onAppear { model.sheetDidAppear() }
        .onDisappear { model.sheetDidDisappear() }
    }

    private var profileList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.string("ftp.profiles.title"))
                    .font(.headline)
                Spacer()
                Button { model.newProfile() } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(L10n.string("ftp.profile.new"))
                .accessibilityLabel(L10n.string("ftp.profile.new"))
                Button {
                    if let selected = model.profiles.first(where: { $0.id == model.selectedProfileID }) {
                        profilePendingDeletion = selected
                    }
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .disabled(model.selectedProfileID == nil)
                .help(L10n.string("ftp.profile.delete"))
                .accessibilityLabel(L10n.string("ftp.profile.delete"))
                .accessibilityIdentifier("ftp.profile.delete")
            }

            if model.profiles.isEmpty {
                FTPEmptyState(
                    title: L10n.string("ftp.profiles.empty"),
                    systemImage: "network",
                    message: L10n.string("ftp.profiles.emptyHint")
                )
            } else {
                List(model.profiles, selection: $model.selectedProfileID) { profile in
                    Button {
                        model.selectProfile(profile)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).lineLimit(1)
                            Text("\(profile.protocolKind.rawValue.uppercased()) · \(profile.host)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .tag(profile.id)
                    .contextMenu {
                        Button(L10n.string("ftp.profile.delete"), systemImage: "trash", role: .destructive) {
                            profilePendingDeletion = profile
                        }
                        .accessibilityIdentifier("ftp.profile.delete.context")
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .padding(12)
        .secondaryContentStyle()
    }

    private var connectionDetail: some View {
                VStack(alignment: .leading, spacing: 12) {
            form
            Divider()
            listingView
        }
        .padding(.leading, 16)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.string("ftp.connection.title"))
                .font(.headline)
            HStack {
                ConnectionFormField(
                    label: L10n.string("field.name"),
                    validationMessage: validationMessage(for: .name)
                ) {
                    TextField(L10n.string("ftp.profile.namePlaceholder"), text: $model.draft.name)
                        .focused($focusedProfileField, equals: .name)
                }
                ConnectionFormField(
                    label: L10n.string("sftp.field.host"),
                    validationMessage: validationMessage(for: .host)
                ) {
                    TextField("server.example.com", text: $model.draft.host)
                        .focused($focusedProfileField, equals: .host)
                }
            }
            HStack {
                ConnectionFormField(
                    label: L10n.string("sftp.field.port"),
                    validationMessage: validationMessage(for: .port)
                ) {
                    TextField("21", text: $model.draft.port)
                        .frame(minWidth: 50, maxWidth: 75)
                        .focused($focusedProfileField, equals: .port)
                }
                ConnectionFormField(
                    label: L10n.string("field.path"),
                    guidance: L10n.string("connection.path.defaultHint")
                ) {
                    TextField("/", text: $model.draft.path)
                        .focused($focusedProfileField, equals: .path)
                }
            }
            HStack {
                ConnectionFormField(
                    label: L10n.string("field.username"),
                    validationMessage: validationMessage(for: .username)
                ) {
                    TextField(L10n.string("sftp.username.placeholder"), text: $model.draft.username)
                        .focused($focusedProfileField, equals: .username)
                }
                ConnectionFormField(
                    label: L10n.string("field.password"),
                    validationMessage: validationMessage(for: .password)
                ) {
                    VStack(alignment: .leading, spacing: 5) {
                        SecureField(L10n.string("field.password"), text: $model.draft.password)
                            .focused($focusedProfileField, equals: .password)
                        Toggle(L10n.string("ftp.keychain.savePassword"), isOn: $model.draft.savePasswordToKeychain)
                            .toggleStyle(.checkbox)
                    }
                }
            }
            HStack(spacing: 16) {
                Picker(L10n.string("ftp.protocol.label"), selection: $model.draft.protocolKind) {
                    Text(L10n.string("ftp.protocol.secure")).tag(RemoteProtocol.ftps)
                    Text(L10n.string("ftp.protocol.insecure")).tag(RemoteProtocol.ftp)
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help(L10n.string("ftp.insecure.message"))
                Toggle(L10n.string("ftp.passiveMode"), isOn: $model.draft.passiveMode)
                    .fixedSize()
                Spacer()
            }
            HStack {
                Spacer()
                Button(L10n.string("ftp.profile.save")) {
                    attemptedSave = true
                    focusedProfileField = nil
                    DispatchQueue.main.async { _ = model.saveProfile() }
                }
                if model.isConnecting {
                    Button(L10n.string("dialog.cancel")) { model.cancelConnection() }
                }
                Button(model.isConnecting ? L10n.string("ftp.connecting") : L10n.string("remote.connect")) {
                    attemptedConnect = true
                    model.connect()
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isConnecting)
            }
            Text(L10n.string("ftp.keychain.saveHint"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .secondaryContentStyle()
    }

    private var listingView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.string("ftp.manager.remoteContentTitle"))
                        .font(.headline)
                    Text(model.currentRemotePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if model.isConnected {
                    Button(L10n.string("ftp.action.refresh")) { model.refreshListing() }
                        .disabled(model.isLoadingListing)
                    Button(L10n.string("remote.disconnectFTP")) { model.disconnect() }
                }
            }

            if let location = panelLocation {
                FTPEmptyState(
                    title: L10n.string("connection.connected.endpoint", location.host, String(location.port)),
                    systemImage: "network",
                    message: L10n.string("connection.panelContent")
                )
            } else if !model.isConnected {
                FTPEmptyState(
                    title: L10n.string("remote.disconnected"),
                    systemImage: "network.slash",
                    message: L10n.string("ftp.connection.emptyHint")
                )
            } else if model.isLoadingListing {
                ProgressView(L10n.string("ftp.listing.loading"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(model.listing, selection: $model.selectedEntryID) {
                    TableColumn(L10n.string("field.name")) { entry in
                        Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                            .lineLimit(1)
                    }
                    TableColumn(L10n.string("table.kind")) { entry in
                        Text(entry.isDirectory ? L10n.string("file.directory") : L10n.string("file.file"))
                            .foregroundStyle(.secondary)
                    }
                    TableColumn(L10n.string("table.size")) { entry in
                        Text(entry.isDirectory ? "—" : FileEntry.formattedSize(entry.size ?? 0))
                            .monospacedDigit()
                    }
                }
                .contextMenu {
                    if let selectedEntry = model.selectedEntry, selectedEntry.isDirectory {
                        Button(L10n.string("remote.openDirectory")) { model.openDirectory(selectedEntry) }
                    }
                }
            }

            Text(L10n.string("ftp.manager.capabilities.short"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(L10n.string("ftp.manager.capabilities"))
            HStack {
                Spacer()
                Button(L10n.string("remote.openDirectory")) {
                    if let selectedEntry = model.selectedEntry { model.openDirectory(selectedEntry) }
                }
                .disabled(model.selectedEntry?.isDirectory != true)
                Button(model.isDownloading ? L10n.string("ftp.download.inProgress") : L10n.string("ftp.download.toActivePanel")) {
                    model.downloadSelected(to: localDestination(), completion: onDownloaded)
                }
                .disabled(model.selectedEntry?.isDirectory != false || model.isDownloading)
            }
        }
    }

    private func validationMessage(for field: FTPProfileField) -> String? {
        guard attemptedSave || attemptedConnect else { return nil }
        switch field {
        case .name:
            return model.draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? L10n.string("connection.validation.name") : nil
        case .host:
            return model.draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? L10n.string("connection.validation.host") : nil
        case .port:
            guard let port = Int(model.draft.port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(port) else {
                return L10n.string("connection.validation.port")
            }
            return nil
        case .username:
            return model.draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? L10n.string("connection.validation.username") : nil
        case .password:
            return attemptedConnect && model.draft.password.isEmpty
                ? L10n.string("connection.validation.password") : nil
        case .path:
            return nil
        }
    }

    private var hasInlineValidationIssue: Bool {
        [FTPProfileField.name, .host, .port, .username, .password].contains {
            validationMessage(for: $0) != nil
        }
    }
}

struct ConnectionFormField<Content: View>: View {
    let label: String
    var validationMessage: String? = nil
    var guidance: String? = nil
    let content: Content

    init(
        label: String,
        validationMessage: String? = nil,
        guidance: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.label = label
        self.validationMessage = validationMessage
        self.guidance = guidance
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .trailing)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 3) {
                content
                if let validationMessage {
                    Label(validationMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let guidance {
                    Text(guidance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FTPEmptyState: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
