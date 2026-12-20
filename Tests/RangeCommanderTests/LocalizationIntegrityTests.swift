import Foundation
import XCTest
@testable import RangeCommander

final class LocalizationIntegrityTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let files = ["InfoPlist.strings", "Localizable.strings", "Localizable.stringsdict"]
    private typealias DictionaryEntry = [String: Any]

    private var folders: [URL] {
        get throws {
            try FileManager.default.contentsOfDirectory(
                at: root.appendingPathComponent("Sources/RangeCommander/Resources"), includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "lproj" }
        }
    }

    private let categories = [
        "ar": "zero one two few many other",
        "he": "one two other",
        "ru uk pl lt": "one few many other",
        "cs sk hr sr ro": "one few other",
        "sl": "one two few other",
        "lv": "zero one other",
        "zh-Hans zh-Hant ja ko th vi id ms": "other",
        "en de fr es it pt-BR pt-PT nl hu bg el tr sv da nb fi ca et hi bn ur fa ta te mr fil kk sw pa": "one other"
    ]

    func testCatalogueResolution() {
        let names = categories.keys.flatMap { $0.components(separatedBy: " ") }
        XCTAssertEqual(Set(names).count, 50)
        let cases = [
            "zh-Hans": "zh_CN zh-Hans zh-Hans-SG", "zh-Hant": "zh_TW zh_HK zh-Hant-MO",
            "pt-BR": "pt_BR pt", "pt-PT": "pt_PT pt_AO", "nb": "nb_NO no", "he": "he iw",
            "id": "id in", "fil": "fil tl", "en": "en_GB is", "cs": "cs_CZ", "de": "de_AT",
            "es": "es_MX", "fr": "fr_CA", "sr": "sr_RS"
        ]
        for (expected, identifiers) in cases {
            for id in identifiers.components(separatedBy: " ") {
                let locale = Locale(identifier: id)
                XCTAssertEqual(L10n.catalogueName(available: names, locale: locale), expected, id)
                XCTAssertEqual(L10n.catalogueName(available: names.map { $0.lowercased() }, locale: locale),
                               expected.lowercased(), id)
            }
        }
        let missing = Locale(identifier: "is")
        XCTAssertNil(L10n.catalogueName(available: ["cs"], locale: missing))
        XCTAssertEqual(L10n.string("help.intro", locale: missing), L10n.string("help.intro", locale: Locale(identifier: "en")))
    }

    private func propertyList<T>(_ url: URL) throws -> T {
        do {
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            return try XCTUnwrap(plist as? T, url.path)
        } catch {
            XCTFail("\(url.path): \(error)")
            throw error
        }
    }

    private func strings(_ url: URL) throws -> [String: String] {
        let values: [String: String] = try propertyList(url)
        // The plist reader collapses duplicate keys. Scan assignments separately, skipping comments.
        let text = try String(contentsOf: url, encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"//[^\n]*|/\*[\s\S]*?\*/|("(?:[^"\\]|\\.)*")\s*=\s*"(?:[^"\\]|\\.)*"\s*;"#)
        var seen = Set<String>()
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let key = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(text[range].utf8), format: nil
            ) as? String, "\(url.path): \(text[range])")
            XCTAssertTrue(seen.insert(key).inserted, "\(url.path): duplicate \(key)")
        }
        XCTAssertEqual(seen.symmetricDifference(values.keys), [], "\(url.path): unrecognized keys")
        return values
    }

    func testCatalogueFilesAndStrings() throws {
        let english = try XCTUnwrap(folders.first { $0.lastPathComponent == "en.lproj" })
        let reference = try strings(english.appendingPathComponent("Localizable.strings"))
        let permissions = try strings(english.appendingPathComponent("InfoPlist.strings"))
        XCTAssertFalse(reference.isEmpty)
        XCTAssertEqual(permissions.count, 5)
        for folder in try folders {
            let language = folder.deletingPathExtension().lastPathComponent
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), files, language)
            let values = try strings(folder.appendingPathComponent("Localizable.strings"))
            XCTAssertEqual(Set(reference.keys).symmetricDifference(values.keys), [], "\(language) Localizable.strings")
            for (key, value) in values {
                XCTAssertEqual(Self.placeholders(in: value), reference[key].map(Self.placeholders), "\(language) \(key)")
            }
            let info = try strings(folder.appendingPathComponent("InfoPlist.strings"))
            XCTAssertEqual(Set(permissions.keys).symmetricDifference(info.keys), [], "\(language) InfoPlist.strings")
            for (key, value) in info {
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) \(key)")
            }
        }
    }

    func testPluralCatalogues() throws {
        let english = try XCTUnwrap(folders.first { $0.lastPathComponent == "en.lproj" })
        let file = "Localizable.stringsdict"
        let reference: [String: DictionaryEntry] = try propertyList(english.appendingPathComponent(file))
        XCTAssertFalse(reference.isEmpty)
        for folder in try folders {
            let language = folder.deletingPathExtension().lastPathComponent
            let rules = categories.first { $0.key.components(separatedBy: " ").contains(language) }
            XCTAssertNotNil(rules, "Add \(language) to the plural categories table")
            let required = Set((rules?.value ?? "other").components(separatedBy: " "))
            let entries: [String: DictionaryEntry] = try propertyList(folder.appendingPathComponent(file))
            XCTAssertEqual(Set(reference.keys).symmetricDifference(entries.keys), [], "\(language) \(file)")
            for (key, entry) in entries {
                guard let original = reference[key] else { continue }
                try checkPlural(entry, original, required, "\(language) \(key)")
            }
        }
    }

    private func checkPlural(_ entry: DictionaryEntry, _ original: DictionaryEntry,
                             _ required: Set<String>, _ context: String) throws {
        let formatKey = "NSStringLocalizedFormatKey"
        let format = try XCTUnwrap(entry[formatKey] as? String, context)
        let source = try XCTUnwrap(original[formatKey] as? String, context)
        let variables = Set(original.keys).subtracting([formatKey])
        XCTAssertFalse(variables.isEmpty, context)
        XCTAssertEqual(Set(entry.keys).subtracting([formatKey]), variables, context)
        // Compare plural variables and ordinary arguments together by argument position.
        XCTAssertEqual(Self.placeholders(in: format), Self.placeholders(in: source), context)
        for name in variables {
            let label = "\(context) \(name)"
            XCTAssertTrue(source.contains("#@\(name)@"), label)
            let rule = try XCTUnwrap(entry[name] as? [String: String], label)
            let base = try XCTUnwrap(original[name] as? [String: String], label)
            let spec = "NSStringFormatSpecTypeKey"
            let type = "NSStringFormatValueTypeKey"
            XCTAssertEqual(rule[spec], "NSStringPluralRuleType", label)
            let valueType = try XCTUnwrap(base[type], label)
            XCTAssertEqual(rule[type], valueType, label)
            let forms = Set(rule.keys).subtracting([spec, type])
            XCTAssertEqual(required.subtracting(forms), [], "\(label) missing")
            XCTAssertEqual(forms.subtracting(["zero", "one", "two", "few", "many", "other"]), [], "\(label) invalid")
            for form in forms {
                let text = try XCTUnwrap(rule[form], label)
                let arguments = Self.placeholders(in: text)
                if arguments.isEmpty && ["zero", "one", "two"].contains(form) { continue }
                XCTAssertEqual(arguments, ["1" + valueType], "\(label) \(form)")
            }
        }
    }

    func testProjectCatalogues() throws {
        let names = try folders.map { $0.deletingPathExtension().lastPathComponent }
        let project: DictionaryEntry = try propertyList(root.appendingPathComponent("RangeCommander.xcodeproj/project.pbxproj"))
        let objects = try XCTUnwrap(project["objects"] as? [String: DictionaryEntry])
        let projectID = try XCTUnwrap(project["rootObject"] as? String)
        let regions = try XCTUnwrap(objects[projectID]?["knownRegions"] as? [String])
        XCTAssertEqual(regions.sorted(), (names + ["Base"]).sorted(), "knownRegions")
        for file in files {
            let groups = objects.values.filter { $0["isa"] as? String == "PBXVariantGroup" && $0["name"] as? String == file }
            XCTAssertEqual(groups.count, 1, file)
            let ids = try XCTUnwrap(groups.first?["children"] as? [String], file)
            let registered = try ids.map { id in
                let name = try XCTUnwrap(objects[id]?["name"] as? String, "\(file) \(id)")
                XCTAssertEqual(objects[id]?["path"] as? String, "\(name).lproj/\(file)", "\(name) \(file)")
                return name
            }
            XCTAssertEqual(registered.sorted(), names.sorted(), file)
        }
    }

    func testBundledCatalogues() throws {
        for folder in try folders {
            let language = folder.deletingPathExtension().lastPathComponent
            let locale = Locale(identifier: language)
            let values: [String: String] = try propertyList(folder.appendingPathComponent("Localizable.strings"))
            let key = "help.intro"
            XCTAssertEqual(L10n.string(key, locale: locale), values[key], "\(language) \(key)")
            for count: Int64 in [0, 1, 2, 3, 5, 11, 21, 100] {
                let result = L10n.string("status.items", locale: locale, count)
                let label = "\(language) status.items \(count)"
                XCTAssertNotEqual(result, "status.items", label)
                XCTAssertFalse(result.contains("%#@"), label)
            }
        }
    }

    /// Text, Button and Picker take a localization key from Bundle.main, which the app's catalogs
    /// are not in, so a literal title stays in the language it was written in. Titles go through
    /// L10n instead. This is a simple line scan, not a Swift parser (Audit decision for #200):
    /// it reads the first argument when it is a plain string literal, ignores interpolations
    /// and reports text with letters. Each allowed literal names its file and a reason.
    func testSwiftUIControlTitlesAreNotHardCoded() throws {
        let allowed: [String: String] = [
            "MainView.swift: OK": "The standard alert button reads OK in Czech too; there is no key for it.",
            "BatchRenameSheet.swift: Regex": "A technical term that the Czech interface also uses (see search.regex)."
        ]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources", isDirectory: true)
        let call = try NSRegularExpression(pattern: #"\b(?:Text|Button|Picker)\(""#)
        var found: [String] = []
        var used = Set<String>()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for match in call.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    guard let end = Range(match.range, in: line)?.upperBound else { continue }
                    let text = Self.literalText(line[end...])
                    guard text.unicodeScalars.contains(where: CharacterSet.letters.contains) else { continue }
                    let entry = "\(file.lastPathComponent): \(text)"
                    if allowed[entry] != nil {
                        used.insert(entry)
                    } else {
                        found.append("\(file.lastPathComponent):\(index + 1): \(text)")
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "Use L10n.string for these titles or allow them with a reason")
        XCTAssertEqual(Set(allowed.keys).subtracting(used), [], "Remove allowed literals that no longer occur")
    }

    func testControlTitleScanReadsOnlyTheLiteralText() {
        XCTAssertEqual(Self.literalText(#"Protokol", selection: $kind) {"#), "Protokol")
        XCTAssertEqual(Self.literalText(#"\(name) · \(host)")"#), " · ")
        XCTAssertEqual(Self.literalText(#"\(items.map(\.name).joined(separator: ", ")) → \(target)")"#), " → ")
        XCTAssertEqual(Self.literalText(#"Line\nBreak \"quoted\"")"#), #"LineBreak "quoted""#)
    }

    /// The text of a string literal up to its closing quote, without interpolations and escapes.
    private static func literalText(_ rest: Substring) -> String {
        var text = ""
        var index = rest.startIndex
        while index < rest.endIndex {
            let character = rest[index]
            index = rest.index(after: index)
            if character == "\"" { break }
            guard character == "\\" else { text.append(character); continue }
            guard index < rest.endIndex else { break }
            let escaped = rest[index]
            index = rest.index(after: index)
            if escaped == "(" {
                index = endOfInterpolation(rest, from: index)
            } else if escaped == "\"" || escaped == "\\" {
                text.append(escaped)
            }
        }
        return text
    }

    /// The index after the parenthesis that closes an interpolation, skipping nested strings.
    private static func endOfInterpolation(_ rest: Substring, from start: Substring.Index) -> Substring.Index {
        var depth = 1
        var inString = false
        var index = start
        while index < rest.endIndex, depth > 0 {
            let character = rest[index]
            index = rest.index(after: index)
            if inString {
                if character == "\\", index < rest.endIndex { index = rest.index(after: index) }
                else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                depth -= 1
            }
        }
        return index
    }

    func testPlaceholdersAreOrderedByTheirArgument() {
        XCTAssertEqual(Self.placeholders(in: "100%% %@ is %lld"), ["1@", "2lld"])
        XCTAssertEqual(Self.placeholders(in: "%2$lld %1$@"), ["1@", "2lld"])
        XCTAssertNotEqual(Self.placeholders(in: "%@ %lld"), Self.placeholders(in: "%lld %@"))
        XCTAssertNotEqual(Self.placeholders(in: "%@"), Self.placeholders(in: "%@ %@"))
    }

    /// The position of each argument and its type, sorted by the position.
    private static func placeholders(in value: String) -> [String] {
        var next = 0
        let placeholder = #/%(?:%|(?:(\d+)\$)?(#@[^@]+@|[-+0#]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?[@diouxXfeEgGcsp]))/#
        return value.matches(of: placeholder).compactMap { match -> (Int, String)? in
            guard let type = match.output.2 else { return nil }
            next += 1
            return (match.output.1.flatMap { Int($0) } ?? next, String(type))
        }.sorted { $0 < $1 }.map { "\($0.0)\($0.1)" }
    }
}
