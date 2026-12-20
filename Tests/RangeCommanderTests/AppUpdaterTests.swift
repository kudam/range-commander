import Foundation
import XCTest
@testable import RangeCommander

@MainActor
final class AppUpdaterTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testRepositoryInfoPlistHasValidSparkleConfiguration() throws {
        let plistURL = repoRoot.appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: plistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
        let dictionary = try XCTUnwrap(raw as? [String: Any])

        let config = AppUpdaterConfiguration(infoDictionary: dictionary)
        XCTAssertEqual(
            config.feedURL?.absoluteString,
            "https://kudam.github.io/app-downloads/range-commander/appcast.xml"
        )
        XCTAssertTrue(config.hasPublicKey, "SUPublicEDKey should be a valid 32-byte base64 EdDSA public key")
        XCTAssertTrue(config.enablesAutomaticChecksByDefault)
        XCTAssertTrue(config.isValid)
    }

    func testConfigurationRejectsInsecureOrMalformedFeedURLAndKeys() {
        let validKey = Data(repeating: 0xAB, count: 32).base64EncodedString()

        let httpConfig = AppUpdaterConfiguration(
            feedURLString: "http://example.com/appcast.xml",
            publicEDKey: validKey
        )
        XCTAssertNil(httpConfig.feedURL)
        XCTAssertFalse(httpConfig.isValid)

        let emptyFeedConfig = AppUpdaterConfiguration(
            feedURLString: "   ",
            publicEDKey: validKey
        )
        XCTAssertNil(emptyFeedConfig.feedURL)
        XCTAssertFalse(emptyFeedConfig.isValid)

        let missingKeyConfig = AppUpdaterConfiguration(
            feedURLString: "https://example.com/appcast.xml",
            publicEDKey: ""
        )
        XCTAssertFalse(missingKeyConfig.hasPublicKey)
        XCTAssertFalse(missingKeyConfig.isValid)

        let wrongLengthKeyConfig = AppUpdaterConfiguration(
            feedURLString: "https://example.com/appcast.xml",
            publicEDKey: Data(repeating: 0x01, count: 16).base64EncodedString()
        )
        XCTAssertFalse(wrongLengthKeyConfig.hasPublicKey)
        XCTAssertFalse(wrongLengthKeyConfig.isValid)

        let validConfig = AppUpdaterConfiguration(
            feedURLString: "https://example.com/appcast.xml",
            publicEDKey: validKey,
            enablesAutomaticChecksByDefault: false
        )
        XCTAssertEqual(validConfig.feedURL?.absoluteString, "https://example.com/appcast.xml")
        XCTAssertTrue(validConfig.hasPublicKey)
        XCTAssertTrue(validConfig.isValid)
        XCTAssertFalse(validConfig.enablesAutomaticChecksByDefault)
    }

    func testShouldEnableSparkleGuardsAgainstTestsNonAppBundlesAndInvalidConfig() {
        let validKey = Data(repeating: 0x42, count: 32).base64EncodedString()
        let validConfig = AppUpdaterConfiguration(
            feedURLString: "https://example.com/appcast.xml",
            publicEDKey: validKey
        )
        let appURL = URL(fileURLWithPath: "/Applications/Range Commander.app")
        let cliURL = URL(fileURLWithPath: "/tmp/RangeCommander")

        XCTAssertTrue(
            AppUpdater.shouldEnableSparkle(
                bundleURL: appURL,
                configuration: validConfig,
                environment: [:]
            )
        )
        XCTAssertFalse(
            AppUpdater.shouldEnableSparkle(
                bundleURL: appURL,
                configuration: validConfig,
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            )
        )
        XCTAssertFalse(
            AppUpdater.shouldEnableSparkle(
                bundleURL: cliURL,
                configuration: validConfig,
                environment: [:]
            )
        )
        XCTAssertFalse(
            AppUpdater.shouldEnableSparkle(
                bundleURL: appURL,
                configuration: AppUpdaterConfiguration(feedURLString: nil, publicEDKey: nil),
                environment: [:]
            )
        )
    }

    func testUpdaterDoesNotActivateUnderTestsAndPersistsAutomaticCheckPreference() {
        let defaults = try! isolatedTestDefaults().defaults

        let validKey = Data(repeating: 0x55, count: 32).base64EncodedString()
        let validConfig = AppUpdaterConfiguration(
            feedURLString: "https://example.com/appcast.xml",
            publicEDKey: validKey,
            enablesAutomaticChecksByDefault: true
        )

        let updater = AppUpdater(
            environment: ["XCTestConfigurationFilePath": "/tmp/fake.xctestconfiguration"],
            userDefaults: defaults,
            isDebugBuild: true,
            configurationOverride: validConfig
        )

        XCTAssertFalse(updater.isConfigured)
        XCTAssertFalse(updater.canCheckForUpdates)
        XCTAssertTrue(updater.automaticallyChecksForUpdates)

        // Safe no-op when unconfigured in tests.
        updater.checkForUpdates()
        XCTAssertFalse(updater.canCheckForUpdates)

        updater.automaticallyChecksForUpdates = false
        XCTAssertEqual(defaults.object(forKey: AppUpdater.automaticChecksDefaultsKey) as? Bool, false)

        let reloaded = AppUpdater(
            environment: ["XCTestConfigurationFilePath": "/tmp/fake.xctestconfiguration"],
            userDefaults: defaults,
            isDebugBuild: false,
            configurationOverride: validConfig
        )
        XCTAssertFalse(reloaded.automaticallyChecksForUpdates)
    }

    func testUpdateLocalizationStringsExistInCzechAndEnglish() {
        let keys = [
            "updates.checkForUpdates",
            "settings.updates",
            "settings.updates.automaticallyCheck",
            "settings.updates.checkNow",
            "settings.updates.unavailable"
        ]
        for locale in [Locale(identifier: "cs"), Locale(identifier: "en")] {
            for key in keys {
                let value = L10n.string(key, locale: locale)
                XCTAssertNotEqual(value, key, "Missing localization for \(key) in \(locale.identifier)")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
