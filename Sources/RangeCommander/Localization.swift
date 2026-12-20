import Foundation
import Synchronization

private final class LocalizationBundleToken {}

enum L10n {
    #if SWIFT_PACKAGE
    private static let bundle = Bundle.module
    #else
    private static let bundle = Bundle(for: LocalizationBundleToken.self)
    #endif

    static func string(_ key: String, _ arguments: CVarArg...) -> String {
        string(key, locale: Locale.current, arguments: arguments)
    }

    static func string(_ key: String, locale: Locale, _ arguments: CVarArg...) -> String {
        string(key, locale: locale, arguments: arguments)
    }

    private static let catalogues = Mutex<[String: Bundle]>([:])

    static func catalogueName(available: [String], locale: Locale) -> String? {
        // Foundation otherwise picks the first available language on a miss.
        let candidates = available.contains("en") ? available : available + ["en"]
        guard let match = Bundle.preferredLocalizations(
            from: candidates, forPreferences: [locale.identifier, "en"]
        ).first else { return nil }
        return available.first { $0.caseInsensitiveCompare(match) == .orderedSame }
    }

    private static func catalogue(for locale: Locale) -> Bundle {
        catalogues.withLock { cache in
            if let cached = cache[locale.identifier] { return cached }
            let selected = catalogueName(available: bundle.localizations, locale: locale)
                .flatMap { bundle.url(forResource: $0, withExtension: "lproj") }
                .flatMap(Bundle.init(url:)) ?? bundle
            cache[locale.identifier] = selected
            return selected
        }
    }

    private static func string(_ key: String, locale: Locale, arguments: [CVarArg]) -> String {
        let localizedBundle = catalogue(for: locale)
        // Interpolated UI values use printf placeholders in both catalogs. Callers must
        // match each placeholder width/type (for example, Int uses %lld, Int32 uses %d).
        let format = NSLocalizedString(key, bundle: localizedBundle, comment: "")
        return String(format: format, locale: locale, arguments: arguments)
    }
}
