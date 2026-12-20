import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

struct SFTPProfile: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var path: String
    var username: String
    var authenticationType: SFTPAuthenticationType
    var privateKeyFileName: String?

    init(id: UUID = UUID(), name: String, host: String, port: Int = 22, path: String = "/", username: String,
         authenticationType: SFTPAuthenticationType = .password, privateKeyFileName: String? = nil) {
        self.id = id; self.name = name; self.host = host; self.port = port; self.path = path; self.username = username
        self.authenticationType = authenticationType; self.privateKeyFileName = privateKeyFileName
    }

    private enum CodingKeys: String, CodingKey { case id, name, host, port, path, username, authenticationType, privateKeyFileName }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        host = try values.decode(String.self, forKey: .host)
        port = try values.decode(Int.self, forKey: .port)
        path = try values.decode(String.self, forKey: .path)
        username = try values.decode(String.self, forKey: .username)
        authenticationType = try values.decodeIfPresent(SFTPAuthenticationType.self, forKey: .authenticationType) ?? .password
        privateKeyFileName = try values.decodeIfPresent(String.self, forKey: .privateKeyFileName)
    }
}

enum SFTPAuthenticationType: String, Codable, CaseIterable, Identifiable {
    case password
    case privateKey
    /// The SSH agent at `SSH_AUTH_SOCK` (#220). The profile stores nothing secret for it.
    case agent
    var id: String { rawValue }
}

struct SFTPProfileDraft: Equatable {
    var id: UUID?
    var name = ""
    var host = ""
    var port = "22"
    var path = "/"
    var username = ""
    var password = ""
    var authenticationType: SFTPAuthenticationType = .password
    var privateKeyData: Data?
    var privateKeyFileName: String?
    var privateKeyPassphrase = ""

    init(profile: SFTPProfile? = nil) {
        guard let profile else { return }
        id = profile.id; name = profile.name; host = profile.host
        port = String(profile.port); path = profile.path; username = profile.username
        authenticationType = profile.authenticationType; privateKeyFileName = profile.privateKeyFileName
    }

    var profile: SFTPProfile? {
        guard let port = Int(port), (1...65535).contains(port),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SFTPProfile(id: id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                           host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: port,
                           path: path.isEmpty ? "/" : path, username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                           authenticationType: authenticationType, privateKeyFileName: privateKeyFileName)
    }
}

struct SFTPProfileStore {
    static let storageKey = "RangeCommander.sftpProfiles"
    let defaults: UserDefaults
    func load() -> [SFTPProfile] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let profiles = try? JSONDecoder().decode([SFTPProfile].self, from: data) else { return [] }
        return profiles
    }
    func save(_ profiles: [SFTPProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

@MainActor
protocol SFTPProfileSecretStore {
    func read(_ kind: String, profileID: UUID) throws -> String?
    func write(_ value: String, kind: String, profileID: UUID) throws
    func delete(_ kind: String, profileID: UUID) throws
}

/// The Keychain calls that stored secrets use. Tests replace them, so they never touch the real
/// Keychain. The defaults are the real calls.
struct KeychainCalls {
    /// Returns the status and, on success, the matching result.
    var copyMatching: ([String: Any]) -> (status: OSStatus, result: CFTypeRef?) = { query in
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }
    var update: (_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus = {
        SecItemUpdate($0 as CFDictionary, $1 as CFDictionary)
    }
    var add: ([String: Any]) -> OSStatus = { SecItemAdd($0 as CFDictionary, nil) }
    var delete: ([String: Any]) -> OSStatus = { SecItemDelete($0 as CFDictionary) }
}

struct KeychainSFTPProfileSecretStore: SFTPProfileSecretStore {
    /// The Debug build keeps its secrets apart from the installed app's.
    nonisolated static func service(bundleIdentifier: String?) -> String {
        "com.rangecommander.sftp-profile" + (bundleIdentifier == "com.milan.RangeCommander.debug" ? ".debug" : "")
    }

    private let service: String
    private let calls: KeychainCalls

    init(service: String = Self.service(bundleIdentifier: Bundle.main.bundleIdentifier), calls: KeychainCalls = KeychainCalls()) {
        self.service = service
        self.calls = calls
    }

    func read(_ kind: String, profileID: UUID) throws -> String? {
        var query = identity(kind, profileID); query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = calls.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw SFTPManagerError.keychain
        }
        return value
    }
    func write(_ value: String, kind: String, profileID: UUID) throws {
        let query = identity(kind, profileID); let data = Data(value.utf8)
        let status = calls.update(query, [kSecValueData as String: data])
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SFTPManagerError.keychain }
        var add = query; add[kSecValueData as String] = data; add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard calls.add(add) == errSecSuccess else { throw SFTPManagerError.keychain }
    }
    func delete(_ kind: String, profileID: UUID) throws {
        let status = calls.delete(identity(kind, profileID))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SFTPManagerError.keychain
        }
    }
    private func identity(_ kind: String, _ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service + "." + kind,
         kSecAttrAccount as String: id.uuidString]
    }
}

private enum SFTPManagerError: LocalizedError {
    case keychain
    var errorDescription: String? { L10n.string("sftp.keychain.error") }
}

@MainActor
final class SFTPConnectionManagerModel: ObservableObject {
    @Published private(set) var profiles: [SFTPProfile]
    @Published var selectedProfileID: UUID?
    @Published var draft = SFTPProfileDraft()
    @Published private(set) var statusMessage: String?
    @Published private(set) var connectionErrorDetail: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var connectedProfile: SFTPProfile?
    @Published private(set) var pendingFingerprint: String?
    @Published private(set) var changedKeyFingerprints: (old: String, new: String)?
    @Published private(set) var changedKeyEndpoint: (host: String, port: Int)?
    @Published var showTrustConfirmation = false
    @Published private(set) var targetPanelLabel: String?
    var onConnected: ((SFTPConnectionService, RemoteLocation) -> Void)?
    private let profilesStore: SFTPProfileStore
    private let secrets: any SFTPProfileSecretStore
    private var pendingKey: SFTPHostKey?
    private var replacementKey: SFTPHostKey?
    private var replacementProfile: SFTPProfile?
    private var replacementCredential: SFTPAuthenticationCredential?
    private var service: SFTPConnectionService?
    private var task: Task<Void, Never>?
    private var connectionGeneration: UInt64 = 0
    typealias ConnectService = @Sendable (SFTPConnectionService, SFTPProfile, SFTPAuthenticationCredential, SFTPHostKey) async throws -> Void
    private let connectService: ConnectService
    private let disconnectService: @Sendable (SFTPConnectionService) async -> Void
    /// Tests that download something replace it before they connect.
    var serviceFactory: @Sendable () -> SFTPConnectionService = { SFTPConnectionService(quarantine: .native) }
    /// Where the SSH agent listens. Tests inject their own agent's socket; they never read or
    /// change the process environment.
    var agentSocketPath: () -> String? = SFTPAgentSocket.fromEnvironment

    init(profilesStore: SFTPProfileStore = SFTPProfileStore(defaults: .standard), secrets: (any SFTPProfileSecretStore)? = nil,
         connectService: @escaping ConnectService = { service, profile, credential, key in
             try await service.connect(host: profile.host, port: profile.port, username: profile.username,
                                       credential: credential, trustedHostKey: key, rootPath: profile.path)
         },
         disconnectService: @escaping @Sendable (SFTPConnectionService) async -> Void = { await $0.disconnect() }) {
        self.connectService = connectService
        self.disconnectService = disconnectService
        self.profilesStore = profilesStore; self.secrets = secrets ?? KeychainSFTPProfileSecretStore()
        profiles = profilesStore.load()
    }

    func select(_ profile: SFTPProfile) {
        selectedProfileID = profile.id
        draft = SFTPProfileDraft(profile: profile)
        connectionErrorDetail = nil
        do {
            switch profile.authenticationType {
            case .password:
                draft.password = try secrets.read("password", profileID: profile.id) ?? ""
            case .privateKey:
                draft.privateKeyData = try secrets.read("privateKey", profileID: profile.id).map { Data($0.utf8) }
                draft.privateKeyPassphrase = try secrets.read("privateKeyPassphrase", profileID: profile.id) ?? ""
            case .agent:
                break
            }
            statusMessage = nil
        }
        catch { statusMessage = error.localizedDescription }
    }

    func newProfile() {
        selectedProfileID = nil
        draft = SFTPProfileDraft()
        statusMessage = nil
        connectionErrorDetail = nil
    }

    func deleteProfile(_ profileID: UUID) {
        guard profiles.contains(where: { $0.id == profileID }) else { return }
        do {
            for kind in ["password", "privateKey", "privateKeyPassphrase", "hostkey"] {
                try secrets.delete(kind, profileID: profileID)
            }
        } catch {
            statusMessage = error.localizedDescription
            return
        }
        profiles.removeAll { $0.id == profileID }
        profilesStore.save(profiles)
        if selectedProfileID == profileID || draft.id == profileID {
            if let next = profiles.first {
                select(next)
            } else {
                newProfile()
            }
        } else {
            statusMessage = nil
        }
    }

    private func ensureDraftProfile() -> SFTPProfile? {
        if draft.id == nil, draft.profile != nil {
            draft.id = UUID()
        }
        return draft.profile
    }

    func setTargetPanel(_ label: String) {
        targetPanelLabel = label
    }

    func importPrivateKey(from url: URL) {
        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard String(data: data, encoding: .utf8) != nil else {
                statusMessage = L10n.string("sftp.error.privateKeyUnsupported")
                return
            }
            draft.privateKeyData = data
            draft.privateKeyFileName = url.lastPathComponent
            draft.authenticationType = .privateKey
            draft.password = ""
            statusMessage = L10n.string("sftp.privateKey.imported")
        } catch {
            statusMessage = L10n.string("sftp.privateKey.readFailed")
        }
    }

    func choosePrivateKey() {
        let panel = NSOpenPanel()
        panel.title = L10n.string("sftp.privateKey.chooseTitle")
        panel.message = L10n.string("sftp.privateKey.chooseMessage")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importPrivateKey(from: url)
    }

    func saveProfile() -> Bool {
        guard let profile = ensureDraftProfile() else { statusMessage = L10n.string("sftp.profile.invalid"); return false }
        do {
            switch draft.authenticationType {
            case .password:
                if !draft.password.isEmpty { try secrets.write(draft.password, kind: "password", profileID: profile.id) }
            case .privateKey:
                guard let data = draft.privateKeyData, String(data: data, encoding: .utf8) != nil else {
                    statusMessage = L10n.string("sftp.privateKey.missing")
                    return false
                }
                do {
                    _ = try SFTPPrivateKeyParser.authenticationMethod(
                        username: profile.username, data: data,
                        passphrase: draft.privateKeyPassphrase.isEmpty ? nil : draft.privateKeyPassphrase
                    )
                } catch {
                    statusMessage = error.localizedDescription
                    return false
                }
                try secrets.write(String(decoding: data, as: UTF8.self), kind: "privateKey", profileID: profile.id)
                if !draft.privateKeyPassphrase.isEmpty {
                    try secrets.write(draft.privateKeyPassphrase, kind: "privateKeyPassphrase", profileID: profile.id)
                }
            case .agent:
                // Nothing secret: the agent keeps its keys.
                break
            }
        } catch { statusMessage = error.localizedDescription; return false }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile }
        else { profiles.append(profile) }
        profilesStore.save(profiles); draft.id = profile.id; selectedProfileID = profile.id; statusMessage = nil; return true
    }

    func connect() {
        guard let profile = draft.profile else { statusMessage = L10n.string("sftp.profile.invalid"); return }
        let credential: SFTPAuthenticationCredential
        switch draft.authenticationType {
        case .password:
            guard !draft.password.isEmpty else { statusMessage = L10n.string("sftp.profile.invalid"); return }
            credential = .password(draft.password)
        case .privateKey:
            guard let data = draft.privateKeyData else { statusMessage = L10n.string("sftp.privateKey.missing"); return }
            credential = .privateKey(data, passphrase: draft.privateKeyPassphrase.isEmpty ? nil : draft.privateKeyPassphrase)
        case .agent:
            credential = .agent(socketPath: agentSocketPath())
        }
        let generation = beginConnection()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishConnection(generation) }
            do {
                let pinnedText: String? = if let existingID = draft.id {
                    try secrets.read("hostkey", profileID: existingID)
                } else {
                    nil
                }
                if let pinnedText {
                    let trustedKey = try SFTPHostKey(openSSHPublicKey: pinnedText)
                    do {
                        try await connect(profile: profile, credential: credential, key: trustedKey, generation: generation)
                        return
                    } catch SFTPConnectionError.hostKeyNotCaptured {
                        guard isCurrentConnection(generation) else { return }
                        let observed = try await SFTPConnectionService.observeHostKey(host: profile.host, port: profile.port, preferredKey: trustedKey)
                        guard isCurrentConnection(generation) else { return }
                        if observed != trustedKey {
                            changedKeyFingerprints = (SFTPConnectionService.fingerprint(of: trustedKey), SFTPConnectionService.fingerprint(of: observed))
                            changedKeyEndpoint = (profile.host, profile.port)
                            replacementKey = observed
                            replacementProfile = profile
                            replacementCredential = credential
                            statusMessage = L10n.string("sftp.hostkey.changed")
                        } else {
                            showConnectionFailure(SFTPConnectionError.hostKeyNotCaptured, profile: profile)
                        }
                        return
                    } catch {
                        guard isCurrentConnection(generation) else { return }
                        showConnectionFailure(error, profile: profile)
                        return
                    }
                }
                let observed = try await SFTPConnectionService.observeHostKey(host: profile.host, port: profile.port)
                guard isCurrentConnection(generation) else { return }
                pendingKey = observed; pendingFingerprint = SFTPConnectionService.fingerprint(of: observed); showTrustConfirmation = true
            } catch {
                if isCurrentConnection(generation) { showConnectionFailure(error, profile: profile) }
            }
        }
    }

    func trustAndConnect() {
        guard let profile = ensureDraftProfile(), let pendingKey else { return }
        let credential = credentialForCurrentDraft()
        do { try secrets.write(String(openSSHPublicKey: pendingKey), kind: "hostkey", profileID: profile.id) }
        catch { statusMessage = error.localizedDescription; return }
        showTrustConfirmation = false; pendingFingerprint = nil; self.pendingKey = nil
        let generation = beginConnection()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishConnection(generation) }
            do { try await connect(profile: profile, credential: credential, key: pendingKey, generation: generation) }
            catch { if isCurrentConnection(generation) { showConnectionFailure(error, profile: profile) } }
        }
    }

    private func showConnectionFailure(_ error: Error, profile: SFTPProfile) {
        connectionErrorDetail = error.localizedDescription
        statusMessage = L10n.string("connection.failed.endpoint", profile.host, String(profile.port))
    }

    private func credentialForCurrentDraft() -> SFTPAuthenticationCredential {
        switch draft.authenticationType {
        case .password: .password(draft.password)
        case .privateKey: .privateKey(draft.privateKeyData ?? Data(), passphrase: draft.privateKeyPassphrase.isEmpty ? nil : draft.privateKeyPassphrase)
        case .agent: .agent(socketPath: agentSocketPath())
        }
    }

    private func beginConnection() -> UInt64 {
        task?.cancel()
        connectionGeneration &+= 1
        isConnecting = true
        connectionErrorDetail = nil
        statusMessage = L10n.string("connection.connecting.endpoint", draft.host, draft.port)
        return connectionGeneration
    }

    private func isCurrentConnection(_ generation: UInt64) -> Bool {
        !Task.isCancelled && connectionGeneration == generation
    }

    private func finishConnection(_ generation: UInt64) {
        guard connectionGeneration == generation else { return }
        isConnecting = false
        task = nil
    }

    private func connect(profile: SFTPProfile, credential: SFTPAuthenticationCredential, key: SFTPHostKey, generation: UInt64) async throws {
        var profile = profile
        profile.path = profile.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.path.isEmpty { profile.path = "/" }
        let location = try RemoteLocation(scheme: .sftp, host: profile.host, port: profile.port, path: profile.path)
        let newService = serviceFactory()
        do {
            try await connectService(newService, profile, credential, key)
            // Third-party async transport calls may finish after task cancellation.
            // The session stays private until both cancellation and generation checks pass.
            guard isCurrentConnection(generation) else { throw CancellationError() }
        } catch {
            await disconnectService(newService)
            throw error
        }
        service = newService
        statusMessage = nil
        connectionErrorDetail = nil
        connectedProfile = profile
        onConnected?(newService, location)
    }

    func cancelPendingConnection() {
        connectionGeneration &+= 1
        task?.cancel(); task = nil; isConnecting = false; showTrustConfirmation = false; pendingKey = nil; pendingFingerprint = nil
        dismissChangedKeyAlert()
        statusMessage = nil; connectionErrorDetail = nil
    }

    func clearTransientSecrets() {
        cancelPendingConnection()
        draft.password = ""
        draft.privateKeyData = nil
        draft.privateKeyPassphrase = ""
    }

    func cancel() {
        cancelPendingConnection()
        if let service {
            let disconnect = disconnectService
            Task { await disconnect(service) }
        }
        service = nil; connectedProfile = nil
        statusMessage = nil; connectionErrorDetail = nil
    }

    func dismissChangedKeyAlert() {
        changedKeyFingerprints = nil; changedKeyEndpoint = nil
        replacementKey = nil; replacementProfile = nil; replacementCredential = nil
    }

    func replaceChangedHostKey() {
        guard let key = replacementKey, let profile = replacementProfile, let credential = replacementCredential else { return }
        do { try secrets.write(String(openSSHPublicKey: key), kind: "hostkey", profileID: profile.id) }
        catch { statusMessage = error.localizedDescription; return }
        changedKeyFingerprints = nil; changedKeyEndpoint = nil
        replacementKey = nil; replacementProfile = nil; replacementCredential = nil
        statusMessage = nil
        let generation = beginConnection()
        task = Task { [weak self] in
            guard let self else { return }
            defer { finishConnection(generation) }
            do { try await connect(profile: profile, credential: credential, key: key, generation: generation) }
            catch { if isCurrentConnection(generation) { showConnectionFailure(error, profile: profile) } }
        }
    }

}

struct SFTPConnectionManagerView: View {
    var panelLocation: RemoteLocation? = nil
    var panelIsConnected = false
    @Environment(\.dismiss) private var dismiss
    @State private var attemptedSave = false
    @State private var attemptedConnect = false
    @State private var profilePendingDeletion: SFTPProfile?
    @ObservedObject var model: SFTPConnectionManagerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.string("sftp.manager.title")).font(.title2.bold())
                Spacer()
                if let targetPanelLabel = model.targetPanelLabel {
                    Text(L10n.string("ftp.targetPanel", targetPanelLabel))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(L10n.string("connections.saved")).font(.headline)
                        Spacer()
                        Button { model.newProfile() } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.borderless)
                        .help(L10n.string("sftp.profile.new"))
                        .accessibilityLabel(L10n.string("sftp.profile.new"))
                        Button {
                            if let selected = model.profiles.first(where: { $0.id == model.selectedProfileID }) {
                                profilePendingDeletion = selected
                            }
                        } label: {
                            Image(systemName: "minus")
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.selectedProfileID == nil)
                        .help(L10n.string("sftp.profile.delete"))
                        .accessibilityLabel(L10n.string("sftp.profile.delete"))
                        .accessibilityIdentifier("sftp.profile.delete")
                    }
                    if model.profiles.isEmpty {
                        SecondaryEmptyState(title: L10n.string("connections.empty"), systemImage: "network",
                                            message: L10n.string("connections.empty.message"))
                    } else {
                List(model.profiles, selection: $model.selectedProfileID) { profile in
                    Button(profile.name) { model.select(profile) }
                        .buttonStyle(.plain)
                        .tag(profile.id)
                        .contextMenu {
                            Button(L10n.string("sftp.profile.delete"), systemImage: "trash", role: .destructive) {
                                profilePendingDeletion = profile
                            }
                            .accessibilityIdentifier("sftp.profile.delete.context")
                        }
                }.listStyle(.sidebar)
                    }
                }
                .padding(12).frame(width: 210, height: 360)
                .secondaryContentStyle()
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        ConnectionFormField(
                            label: L10n.string("sftp.field.name"),
                            validationMessage: validationMessage(for: .name)
                        ) {
                            TextField(L10n.string("ftp.profile.namePlaceholder"), text: $model.draft.name)
                        }
                        ConnectionFormField(
                            label: L10n.string("sftp.field.host"),
                            validationMessage: validationMessage(for: .host)
                        ) {
                            TextField("server.example.com", text: $model.draft.host)
                        }
                    }
                    HStack {
                        ConnectionFormField(
                            label: L10n.string("sftp.field.port"),
                            validationMessage: validationMessage(for: .port)
                        ) {
                            TextField("22", text: $model.draft.port).frame(minWidth: 50, maxWidth: 75)
                        }
                        ConnectionFormField(
                            label: L10n.string("sftp.field.path"),
                            guidance: L10n.string("connection.path.defaultHint")
                        ) {
                            TextField("/", text: $model.draft.path)
                        }
                    }
                    HStack(alignment: .top) {
                        ConnectionFormField(
                            label: L10n.string("sftp.field.username"),
                            validationMessage: validationMessage(for: .username)
                        ) {
                            TextField(L10n.string("sftp.username.placeholder"), text: $model.draft.username)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(L10n.string("sftp.field.authentication"))
                                .foregroundStyle(.secondary)
                            Picker(L10n.string("sftp.field.authentication"), selection: $model.draft.authenticationType) {
                                Text(L10n.string("sftp.authentication.password")).tag(SFTPAuthenticationType.password)
                                Text(L10n.string("sftp.authentication.privateKey")).tag(SFTPAuthenticationType.privateKey)
                                Text(L10n.string("sftp.authentication.agent")).tag(SFTPAuthenticationType.agent)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                    }
                    switch model.draft.authenticationType {
                    case .password:
                        ConnectionFormField(
                            label: L10n.string("sftp.field.password"),
                            validationMessage: validationMessage(for: .password),
                            guidance: L10n.string("sftp.password.keychainHint")
                        ) {
                            SecureField(L10n.string("sftp.field.password"), text: $model.draft.password)
                        }
                    case .privateKey:
                        ConnectionFormField(
                            label: L10n.string("sftp.field.privateKey"),
                            validationMessage: validationMessage(for: .privateKey)
                        ) {
                            HStack {
                                Button(L10n.string("sftp.privateKey.choose")) { model.choosePrivateKey() }
                                    .help(L10n.string("sftp.privateKey.supportedFormats"))
                                Text(model.draft.privateKeyFileName ?? L10n.string("sftp.privateKey.none"))
                                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            }
                        }
                        ConnectionFormField(
                            label: L10n.string("sftp.privateKey.passphrase"),
                            guidance: L10n.string("sftp.privateKey.keychainHint")
                        ) {
                            SecureField(L10n.string("sftp.privateKey.passphrase"), text: $model.draft.privateKeyPassphrase)
                        }
                    case .agent:
                        Text(L10n.string("sftp.agent.hint"))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Spacer()
                        Button(L10n.string("sftp.profile.save")) {
                            attemptedSave = true
                            _ = model.saveProfile()
                        }
                        if model.isConnecting { Button(L10n.string("dialog.cancel")) { model.cancelPendingConnection() } }
                        Button(model.isConnecting ? L10n.string("sftp.connecting") : L10n.string("sftp.connect")) {
                            attemptedConnect = true
                            model.connect()
                        }
                        .buttonStyle(.borderedProminent).disabled(model.isConnecting)

                    }
                    if let location = panelLocation {
                        Text(L10n.string(panelIsConnected ? "connection.connected.endpoint" : "connection.disconnected.endpoint",
                                         location.host, String(location.port))).foregroundStyle(.secondary)
                    }
                    if let detail = model.connectionErrorDetail, !model.isConnecting {
                        DisclosureGroup(L10n.string("connection.technicalDetails")) { Text(detail).textSelection(.enabled) }
                    }
                    if let message = model.statusMessage, !hasInlineValidationIssue {
                        Text(message).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(12)
                .secondaryContentStyle()
            }
            HStack { Spacer(); Button(L10n.string("dialog.cancel")) { model.clearTransientSecrets(); dismiss() } }
        }.padding(20).frame(width: 900, height: 470)
        .secondaryScreenStyle()
        .confirmationDialog(
            L10n.string("sftp.profile.delete.confirmTitle"),
            isPresented: Binding(
                get: { profilePendingDeletion != nil },
                set: { if !$0 { profilePendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let profilePendingDeletion {
                Button(L10n.string("sftp.profile.delete"), role: .destructive) {
                    model.deleteProfile(profilePendingDeletion.id)
                    self.profilePendingDeletion = nil
                }
                Button(L10n.string("dialog.cancel"), role: .cancel) {
                    self.profilePendingDeletion = nil
                }
            }
        } message: {
            if let profilePendingDeletion {
                Text(L10n.string("sftp.profile.delete.confirmMessage", profilePendingDeletion.name))
            }
        }
        .confirmationDialog(L10n.string("sftp.hostkey.confirmTitle"), isPresented: $model.showTrustConfirmation, titleVisibility: .visible) {
            Button(L10n.string("sftp.hostkey.trust")) { model.trustAndConnect() }
            Button(L10n.string("dialog.cancel"), role: .cancel) { model.cancel() }
        } message: {
            if let profile = model.draft.profile {
                Text(L10n.string("sftp.hostkey.confirmMessage", profile.host, String(profile.port), model.pendingFingerprint ?? ""))
            }
        }
        .alert(L10n.string("sftp.hostkey.changedTitle"), isPresented: Binding(get: { model.changedKeyFingerprints != nil }, set: { if !$0 { model.dismissChangedKeyAlert() } })) {
            Button(L10n.string("sftp.hostkey.reject"), role: .cancel) { model.dismissChangedKeyAlert() }
            Button(L10n.string("sftp.hostkey.replace"), role: .destructive) { model.replaceChangedHostKey() }
        } message: {
            if let values = model.changedKeyFingerprints, let endpoint = model.changedKeyEndpoint {
                Text(L10n.string("sftp.hostkey.changedMessage", endpoint.host, String(endpoint.port), values.old, values.new))
            }
        }
        .onDisappear { model.clearTransientSecrets() }
    }

    private var hasInlineValidationIssue: Bool {
        SFTPFormField.allCases.contains { validationMessage(for: $0) != nil }
    }

    private func validationMessage(for field: SFTPFormField) -> String? {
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
            return attemptedConnect && model.draft.authenticationType == .password && model.draft.password.isEmpty
                ? L10n.string("connection.validation.password") : nil
        case .privateKey:
            return (attemptedConnect || attemptedSave) && model.draft.authenticationType == .privateKey && model.draft.privateKeyData == nil
                ? L10n.string("sftp.privateKey.missing") : nil
        }
    }

    private enum SFTPFormField: CaseIterable {
        case name, host, port, username, password, privateKey
    }
}

#if DEBUG || SFTP_DEBUG_ACCEPTANCE
/// Opt-in rendered acceptance uses disposable loopback data and an in-memory
/// secret store. The normal app path, including all Release builds, uses Keychain.
@MainActor
enum SFTPDebugAcceptance {
    private struct Configuration: Decodable {
        let port: Int
        let username: String
        let defaultsSuite: String
    }
    private final class Secrets: SFTPProfileSecretStore {
        var values: [String: String] = [:]
        func read(_ kind: String, profileID: UUID) throws -> String? { values["\(profileID).\(kind)"] }
        func write(_ value: String, kind: String, profileID: UUID) throws { values["\(profileID).\(kind)"] = value }
        func delete(_ kind: String, profileID: UUID) throws { values.removeValue(forKey: "\(profileID).\(kind)") }
    }
    static func makeModelIfRequested() -> AppModel? {
        guard Bundle.main.bundleIdentifier == "com.milan.RangeCommander.debug",
              let path = ProcessInfo.processInfo.environment["RC_SFTP_ACCEPTANCE_DIRECTORY"] else { return nil }
        let directory = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        // A malformed opt-in must not silently fall back to the owner's Keychain.
        do {
            let temporaryRoot = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath()
            guard directory.deletingLastPathComponent() == temporaryRoot,
                  directory.lastPathComponent.hasPrefix("RangeCommander-SFTPAcceptance-") else {
                throw SFTPConnectionError.invalidRemotePath
            }
            let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: directory.appendingPathComponent("fixture.json")))
            guard (1024...65535).contains(config.port), config.defaultsSuite.hasPrefix("RangeCommander.SFTPAcceptance.") else {
                throw SFTPConnectionError.invalidRemotePath
            }
            let defaults = UserDefaults(suiteName: config.defaultsSuite)!
            defaults.removePersistentDomain(forName: config.defaultsSuite)
            let model = AppModel(userDefaults: defaults, sftpSecrets: Secrets())
            model.leftPanel.navigate(to: directory.appendingPathComponent("local"))
            model.rightPanel.navigate(to: directory.appendingPathComponent("local"))
            model.sftpManager.draft.name = "Disposable loopback SFTP"
            model.sftpManager.draft.host = "127.0.0.1"
            model.sftpManager.draft.port = String(config.port)
            model.sftpManager.draft.username = config.username
            model.sftpManager.draft.path = directory.appendingPathComponent("remote").path
            model.sftpManager.draft.authenticationType = .privateKey
            model.sftpManager.draft.privateKeyData = try Data(contentsOf: directory.appendingPathComponent("user"))
            model.sftpManager.draft.privateKeyFileName = "Disposable acceptance key"
            guard model.sftpManager.saveProfile() else { throw SFTPConnectionError.invalidPrivateKey }
            model.openSFTPManager()
            return model
        } catch {
            preconditionFailure("Invalid disposable SFTP acceptance fixture: \(error.localizedDescription)")
        }
    }
}
#endif
