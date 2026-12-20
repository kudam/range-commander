import AppKit
import XCTest
@testable import RangeCommander

/// #228: Go > Show Trash in Finder only asks the system to show the user's Trash. Every test
/// injects the opener and checks only the location it was given. No test calls the real
/// opener, opens Finder, lists or reads the Trash, or moves anything to it.
@MainActor
final class ShowTrashCommandTests: XCTestCase {
    private func makeModel() throws -> AppModel {
        _ = NSApplication.shared
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults)
        // Never reach the real opener, even if a test forgets to replace it.
        model.trashOpener = { url in
            XCTFail("Unexpected real Trash opener call for \(url.path)")
            return true
        }
        return model
    }

    func testCommandIsRegisteredWithoutDefaultKeyAndLocalized() {
        let command = AppShortcuts.Command.showTrash
        // Shift-Command-Delete is Finder's Empty Trash; the command has no key at all.
        XCTAssertNil(command.defaultShortcut)
        XCTAssertEqual(L10n.string(command.titleKey, locale: Locale(identifier: "cs")), "Zobrazit Koš ve Finderu")
        XCTAssertEqual(L10n.string(command.titleKey, locale: Locale(identifier: "en")), "Show Trash in Finder")
        let grouped = ShortcutSettingsGroups.all.flatMap(\.commands)
        XCTAssertEqual(grouped.filter { $0 == command }.count, 1)
        XCTAssertEqual(ShortcutSettingsGroups.all.first { $0.commands.contains(command) }?.key, "navigation")
        XCTAssertFalse(command.usesOtherPanel)
    }

    func testGoMenuListsTheCommand() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/RangeCommander/RangeCommanderApp.swift"),
                                encoding: .utf8)
        let goMenu = try XCTUnwrap(source.range(of: #"CommandMenu(L10n.string("menu.go"))"#), "Go menu not found")
        let nextMenu = try XCTUnwrap(source.range(of: "CommandGroup(", range: goMenu.upperBound..<source.endIndex))
        let body = source[goMenu.upperBound..<nextMenu.lowerBound]
        XCTAssertTrue(body.contains("command: .showTrash"), "Go menu has no Show Trash in Finder item")
    }

    func testCommandPassesOnlyTheUserTrashLocationToTheOpener() throws {
        let model = try makeModel()
        var opened: [URL] = []
        model.trashOpener = { opened.append($0); return true }
        XCTAssertTrue(model.canPerformMenuCommand(.showTrash))

        model.performMenuCommand(.showTrash)

        // Resolving the location does not list or read the Trash.
        let expected = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false)
        XCTAssertEqual(opened.map(\.standardizedFileURL), [expected.standardizedFileURL])
        XCTAssertNil(model.errorMessage)
    }

    func testFailedOpenShowsAnError() throws {
        let model = try makeModel()
        var calls = 0
        model.trashOpener = { _ in calls += 1; return false }

        model.performMenuCommand(.showTrash)

        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.errorMessage, L10n.string("navigation.showTrash.failed"))
        XCTAssertNotEqual(L10n.string("navigation.showTrash.failed", locale: Locale(identifier: "cs")),
                          "navigation.showTrash.failed")
        XCTAssertNotEqual(L10n.string("navigation.showTrash.failed", locale: Locale(identifier: "en")),
                          "navigation.showTrash.failed")
    }

    func testUnavailableTrashLocationShowsAnErrorWithoutOpening() throws {
        let model = try makeModel()
        model.trashLocationProvider = { throw CocoaError(.fileNoSuchFile) }
        var calls = 0
        model.trashOpener = { _ in calls += 1; return true }

        model.performMenuCommand(.showTrash)

        XCTAssertEqual(calls, 0)
        XCTAssertEqual(model.errorMessage, L10n.string("navigation.showTrash.failed"))
    }

    func testCommandIsUnavailableWhileAModalIsPresented() throws {
        let model = try makeModel()
        model.errorMessage = "busy"
        XCTAssertTrue(model.hasBlockingModalPresentation, "Precondition: an error alert blocks commands")
        XCTAssertFalse(model.canPerformMenuCommand(.showTrash))
    }
}
