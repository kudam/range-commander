import Combine
import Foundation
import Sparkle

struct AppUpdaterConfiguration: Equatable {
    let feedURLString: String?
    let publicEDKey: String?
    let enablesAutomaticChecksByDefault: Bool

    var feedURL: URL? {
        guard let raw = feedURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    var hasPublicKey: Bool {
        guard let key = publicEDKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return false
        }
        return Data(base64Encoded: key)?.count == 32
    }

    var isValid: Bool {
        feedURL != nil && hasPublicKey
    }

    init(
        feedURLString: String?,
        publicEDKey: String?,
        enablesAutomaticChecksByDefault: Bool = true
    ) {
        self.feedURLString = feedURLString
        self.publicEDKey = publicEDKey
        self.enablesAutomaticChecksByDefault = enablesAutomaticChecksByDefault
    }

    init(infoDictionary: [String: Any]?) {
        self.feedURLString = infoDictionary?["SUFeedURL"] as? String
        self.publicEDKey = infoDictionary?["SUPublicEDKey"] as? String
        if let value = infoDictionary?["SUEnableAutomaticChecks"] as? Bool {
            self.enablesAutomaticChecksByDefault = value
        } else if let number = infoDictionary?["SUEnableAutomaticChecks"] as? NSNumber {
            self.enablesAutomaticChecksByDefault = number.boolValue
        } else {
            self.enablesAutomaticChecksByDefault = true
        }
    }
}

@MainActor
final class AppUpdater: ObservableObject {
    nonisolated static let automaticChecksDefaultsKey = "SUEnableAutomaticChecks"

    nonisolated static var defaultIsDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    @Published private(set) var canCheckForUpdates: Bool
    @Published private(set) var isConfigured: Bool
    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            guard !isSyncingFromUpdater else { return }
            if let updater = controller?.updater {
                if updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                    updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
                }
            } else {
                userDefaults.set(automaticallyChecksForUpdates, forKey: Self.automaticChecksDefaultsKey)
            }
        }
    }

    let configuration: AppUpdaterConfiguration

    private let controller: SPUStandardUpdaterController?
    private let userDefaults: UserDefaults
    private var hasStartedUpdater: Bool
    private var isSyncingFromUpdater = false
    private var cancellables: Set<AnyCancellable> = []

    nonisolated static func isRunningTests(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
    }

    nonisolated static func shouldEnableSparkle(
        bundleURL: URL,
        configuration: AppUpdaterConfiguration,
        environment: [String: String]
    ) -> Bool {
        guard !isRunningTests(environment: environment) else { return false }
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }
        return configuration.isValid
    }

    init(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard,
        isDebugBuild: Bool = AppUpdater.defaultIsDebugBuild,
        configurationOverride: AppUpdaterConfiguration? = nil
    ) {
        let configuration = configurationOverride ?? AppUpdaterConfiguration(infoDictionary: bundle.infoDictionary)
        self.configuration = configuration
        self.userDefaults = userDefaults

        if Self.shouldEnableSparkle(
            bundleURL: bundle.bundleURL,
            configuration: configuration,
            environment: environment
        ) {
            let startImmediately = !isDebugBuild
            let controller = SPUStandardUpdaterController(
                startingUpdater: startImmediately,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            self.controller = controller
            self.hasStartedUpdater = startImmediately
            self.isConfigured = true
            self.canCheckForUpdates = startImmediately ? controller.updater.canCheckForUpdates : true
            self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates

            controller.updater.publisher(for: \.canCheckForUpdates)
                .sink { [weak self] value in
                    guard let self else { return }
                    self.canCheckForUpdates = self.hasStartedUpdater ? value : true
                }
                .store(in: &cancellables)

            controller.updater.publisher(for: \.automaticallyChecksForUpdates)
                .sink { [weak self] value in
                    guard let self, self.automaticallyChecksForUpdates != value else { return }
                    self.isSyncingFromUpdater = true
                    self.automaticallyChecksForUpdates = value
                    self.isSyncingFromUpdater = false
                }
                .store(in: &cancellables)
        } else {
            self.controller = nil
            self.hasStartedUpdater = false
            self.isConfigured = false
            self.canCheckForUpdates = false
            if let stored = userDefaults.object(forKey: Self.automaticChecksDefaultsKey) as? Bool {
                self.automaticallyChecksForUpdates = stored
            } else {
                self.automaticallyChecksForUpdates = configuration.enablesAutomaticChecksByDefault
            }
        }
    }

    func checkForUpdates() {
        guard let controller, isConfigured else { return }
        if !hasStartedUpdater {
            controller.startUpdater()
            hasStartedUpdater = true
            canCheckForUpdates = controller.updater.canCheckForUpdates
            guard controller.updater.canCheckForUpdates else { return }
        }
        controller.checkForUpdates(nil)
    }
}
