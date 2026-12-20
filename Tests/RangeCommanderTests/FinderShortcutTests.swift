@preconcurrency import AppKit
import Foundation
import KeyboardShortcuts
import XCTest
@testable import RangeCommander

/// #202: Finder keys and the Enclosing Folder command. Keys are sent straight to
/// `MainView.handleKeyEvent`; no test sends mouse events, uses the real Trash or reads the
/// owner's settings. Shortcut assignments live in this test process's own defaults and are
/// restored after each test.
extension RangeCommanderTests {
    private struct ExpectedCommand {
        let rawValue: String
        let shortcut: KeyboardShortcuts.Shortcut?
    }

    private var finderCommands: [ExpectedCommand] {
        [
            .init(rawValue: "back", shortcut: .init(.leftBracket, modifiers: .command)),
            .init(rawValue: "forward", shortcut: .init(.rightBracket, modifiers: .command)),
            .init(rawValue: "home", shortcut: .init(.h, modifiers: [.command, .shift])),
            .init(rawValue: "parentFolder", shortcut: .init(.upArrow, modifiers: .command)),
            .init(rawValue: "itemInfo", shortcut: .init(.i, modifiers: .command)),
            .init(rawValue: "showHiddenFiles", shortcut: .init(.period, modifiers: [.command, .shift])),
            .init(rawValue: "copyPath", shortcut: .init(.c, modifiers: [.command, .option])),
            .init(rawValue: "swapPanels", shortcut: nil),
            .init(rawValue: "openInOtherPanel", shortcut: nil),
            .init(rawValue: "selectByMask", shortcut: nil),
            .init(rawValue: "invertSelection", shortcut: nil),
            .init(rawValue: "duplicate", shortcut: nil),
            .init(rawValue: "copyAs", shortcut: nil),
            .init(rawValue: "newFile", shortcut: nil),
            .init(rawValue: "compareContents", shortcut: nil),
            .init(rawValue: "compareBytes", shortcut: nil),
            .init(rawValue: "comparePanels", shortcut: nil),
            .init(rawValue: "checksum", shortcut: nil),
            .init(rawValue: "folderSize", shortcut: nil),
            .init(rawValue: "folderSizes", shortcut: nil),
            .init(rawValue: "symbolicLink", shortcut: nil)
        ]
    }

    private func finderCommand(_ rawValue: String) throws -> AppShortcuts.Command {
        try XCTUnwrap(AppShortcuts.Command(rawValue: rawValue), "Missing command \(rawValue)")
    }

    private func savedShortcutAssignments() -> [(AppShortcuts.Command, KeyboardShortcuts.Shortcut?)] {
        AppShortcuts.Command.allCases.map { ($0, AppShortcuts.shared.shortcut($0)) }
    }

    private func restoreShortcutAssignments(_ saved: [(AppShortcuts.Command, KeyboardShortcuts.Shortcut?)]) {
        for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) }
    }

    private func keyEvent(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, _ characters: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode
        ))
    }

    private var commandUp: NSEvent { get throws { try keyEvent(126, [.command, .numericPad, .function], "\u{F700}") } }
    private var commandDown: NSEvent { get throws { try keyEvent(125, [.command, .numericPad, .function], "\u{F701}") } }
    private var commandDelete: NSEvent { get throws { try keyEvent(51, .command, "\u{7F}") } }
    private var f8: NSEvent { get throws { try keyEvent(100, .function, "\u{F70B}") } }

    /// A window whose list, text field or terminal can hold the focus, like the main window.
    private func keyWindow() -> (NSWindow, NSTableView, NSTextField, NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let table = NSTableView()
        let textField = NSTextField()
        let terminal = TerminalUtilityState().terminal
        [table, textField, terminal].forEach { window.contentView?.addSubview($0) }
        XCTAssertTrue(window.makeFirstResponder(table))
        return (window, table, textField, terminal)
    }

    private func folderFixture(_ names: [String]) throws -> URL {
        let root = try temporaryDirectory()
        for name in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        return root
    }

    private func loadedModel(at directory: URL, calls: FileOperationCalls = FileOperationCalls(),
                             pasteboard: NSPasteboard = .general) async throws -> AppModel {
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileClipboardPasteboard: pasteboard, fileOperationCalls: calls)
        model.activate(.left)
        model.leftPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        return model
    }

    // MARK: Commands, defaults and settings

    func testFinderCommandsAreCustomizableWithTheirFinderDefaults() throws {
        _ = NSApplication.shared
        let grouped = ShortcutSettingsGroups.all.flatMap(\.commands)
        for expected in finderCommands {
            let command = try finderCommand(expected.rawValue)
            let defaultShortcut: KeyboardShortcuts.Shortcut? = command.defaultShortcut
            XCTAssertEqual(defaultShortcut, expected.shortcut, expected.rawValue)
            XCTAssertEqual(grouped.filter { $0 == command }.count, 1, "\(expected.rawValue) is listed once in Settings")
            XCTAssertFalse(command.worksDuringTextEntry, expected.rawValue)
            for locale in [Locale(identifier: "en"), Locale(identifier: "cs")] {
                XCTAssertNotEqual(L10n.string(command.titleKey, locale: locale), command.titleKey, expected.rawValue)
            }
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: true, terminalFocused: false, modalPresented: false))
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: true, modalPresented: false))
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: false, modalPresented: true))
            XCTAssertTrue(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: false, modalPresented: false))
        }
        XCTAssertEqual(Set(grouped), Set(AppShortcuts.Command.allCases))
        XCTAssertEqual(grouped.count, AppShortcuts.Command.allCases.count)
        let parent = try finderCommand("parentFolder")
        XCTAssertEqual(L10n.string(parent.titleKey, locale: Locale(identifier: "en")), "Enclosing Folder")
        XCTAssertEqual(L10n.string(parent.titleKey, locale: Locale(identifier: "cs")), "Nadřazená složka")
    }

    func testDefaultShortcutsAvoidFixedAndStandardKeysAndRecordingRules() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        registry.restoreDefaults()

        let assigned: [(AppShortcuts.Command, KeyboardShortcuts.Shortcut)] = AppShortcuts.Command.allCases.compactMap { command in
            let shortcut: KeyboardShortcuts.Shortcut? = command.defaultShortcut
            return shortcut.map { (command, $0) }
        }
        XCTAssertEqual(Set(assigned.map(\.1)).count, assigned.count, "No two default keys collide")
        // Keys matched by their physical position.
        let fixed: [KeyboardShortcuts.Shortcut] = [
            .init(.return), .init(.tab), .init(.delete),
            .init(.downArrow, modifiers: .command), .init(.delete, modifiers: .command),
            .init(.delete, modifiers: [.command, .option])
        ]
        // Keys matched by their character, as the menu and Quick Access match them (any layout).
        let fixedCharacters: [(String, NSEvent.ModifierFlags)] = [("v", [.command, .option]), ("d", .command)]
        let standardCharacters = ["a", "c", "v", "x", "z", "w", "q", "h", ",", "m"]
        for (command, shortcut) in assigned {
            XCTAssertFalse(fixed.contains(shortcut), "\(command) takes the fixed key \(shortcut)")
            let character = shortcut.nsMenuItemKeyEquivalent?.lowercased() ?? ""
            XCTAssertFalse(fixedCharacters.contains { $0.0 == character && $0.1 == shortcut.modifiers },
                           "\(command) takes the fixed key \(shortcut)")
            // Undo and Close Tab are the app's own ⌘Z and ⌘W.
            let ownStandardKey = (command == .undo && character == "z") || (command == .closeTab && character == "w")
            if !ownStandardKey && shortcut.modifiers == .command {
                XCTAssertFalse(standardCharacters.contains(character), "\(command) takes the standard key \(shortcut)")
            }
            XCTAssertNotNil(shortcut.toSwiftUI, "\(command)")
            XCTAssertEqual(registry.validate(shortcut, for: command), .allow, "\(command) can record its own default again")
        }

        let parent = try finderCommand("parentFolder")
        for reserved in [KeyboardShortcuts.Shortcut(.downArrow, modifiers: .command), .init(.delete, modifiers: .command)] {
            for command in [AppShortcuts.Command.refresh, parent] {
                if case .allow = registry.validate(reserved, for: command) {
                    XCTFail("\(reserved) is fixed and cannot be given to \(command)")
                }
            }
        }
        KeyboardShortcuts.setShortcut(nil, for: parent.name)
        if case .allow = registry.validate(.init(.upArrow, modifiers: .command), for: .refresh) {
            XCTFail("Only Enclosing Folder may use ⌘↑")
        }
        XCTAssertEqual(registry.validate(.init(.upArrow, modifiers: .command), for: parent), .allow)
    }

    func testNewDefaultsNeverShadowAnExistingCustomBinding() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        let commandI = KeyboardShortcuts.Shortcut(.i, modifiers: .command)
        let commandBracket = KeyboardShortcuts.Shortcut(.leftBracket, modifiers: .command)
        let optionCommandC = KeyboardShortcuts.Shortcut(.c, modifiers: [.command, .option])
        KeyboardShortcuts.setShortcut(commandI, for: AppShortcuts.Command.refresh.name)
        KeyboardShortcuts.setShortcut(commandBracket, for: AppShortcuts.Command.search.name)
        KeyboardShortcuts.setShortcut(optionCommandC, for: AppShortcuts.Command.newTab.name)
        // Simulate upgrading preferences from before these commands existed.
        for rawValue in ["itemInfo", "back", "copyPath"] {
            UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_rc-" + rawValue)
        }
        XCTAssertNil(registry.shortcut(try finderCommand("itemInfo")))
        XCTAssertNil(registry.shortcut(try finderCommand("back")))
        XCTAssertNil(registry.shortcut(try finderCommand("copyPath")))
        XCTAssertEqual(registry.command(for: try keyEvent(34, .command, "i")), .refresh)
        XCTAssertEqual(registry.command(for: try keyEvent(33, .command, "[")), .search)
        XCTAssertEqual(registry.command(for: try keyEvent(8, [.command, .option], "c")), .newTab)
        XCTAssertEqual(registry.displayLabel(try finderCommand("itemInfo")), L10n.string("help.shortcut.unassigned"))
    }

    func testMenuBindingSkipsPlacesAndVolumesWithACommandsTitle() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        registry.restoreDefaults()
        let back = try finderCommand("back")
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.string(back.titleKey), action: nil, keyEquivalent: "")
        menu.addItem(item)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L10n.string("menu.go.volumes")))
        // A disk that happens to be named like the command.
        let volume = NSMenuItem(title: L10n.string(back.titleKey), action: nil, keyEquivalent: "")
        menu.addItem(volume)
        menu.addItem(.sectionHeader(title: L10n.string("menu.go.places")))
        let place = NSMenuItem(title: L10n.string(back.titleKey), action: nil, keyEquivalent: "")
        menu.addItem(place)
        registry.bindMenuItems(in: menu)
        let shortcut = try XCTUnwrap(registry.shortcut(back))
        // The physical ⌘[ key; its character depends on the keyboard layout.
        XCTAssertEqual(shortcut, .init(.leftBracket, modifiers: .command))
        XCTAssertEqual(item.keyEquivalent, try XCTUnwrap(shortcut.nsMenuItemKeyEquivalent))
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        XCTAssertEqual(volume.keyEquivalent, "", "A disk named Back never takes ⌘[")
        XCTAssertEqual(place.keyEquivalent, "", "A place named Back never takes ⌘[")
    }

    // MARK: ⌘↑, Backspace and ".."

    func testCommandUpGoesToTheParentAndSelectsTheFolderJustLeft() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let root = try folderFixture(["alpha", "sub", "zeta"])
        let model = try await loadedModel(at: root.appendingPathComponent("sub"))
        let (window, _, _, _) = keyWindow()
        let revealBefore = model.leftPanel.revealSelectionRequest

        XCTAssertTrue(MainView.handleKeyEvent(try commandUp, model: model, keyWindow: window, toggleTerminal: {}))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.selectedEntries.map(\.name), ["sub"])
        XCTAssertNotEqual(model.leftPanel.revealSelectionRequest, revealBefore, "The list scrolls to the folder")
    }

    func testBackspaceAndTheParentRowSelectTheFolderJustLeft() async throws {
        let root = try folderFixture(["alpha", "sub"])
        let model = try await loadedModel(at: root.appendingPathComponent("sub"))
        let (window, _, _, _) = keyWindow()
        let backspace = try keyEvent(51, [], "\u{7F}")
        XCTAssertTrue(MainView.handleKeyEvent(backspace, model: model, keyWindow: window, toggleTerminal: {}))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.selectedEntries.map(\.name), ["sub"])

        model.leftPanel.navigate(to: root.appendingPathComponent("alpha"))
        try await waitForPanel(model.leftPanel)
        model.leftPanel.setParentRowSelected(true)
        model.openSelection()
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.selectedEntries.map(\.name), ["alpha"])
    }

    func testParentSelectionIsSkippedForHiddenFoldersAndLaterNavigation() async throws {
        let root = try folderFixture([".secret", "sub", "other"])
        let model = try await loadedModel(at: root.appendingPathComponent(".secret"))
        XCTAssertFalse(model.leftPanel.showHiddenLocalFiles)
        model.goParent()
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL)
        XCTAssertTrue(model.leftPanel.selection.isEmpty, "A hidden folder is not shown, so nothing is selected")

        // The user goes elsewhere before the parent's listing arrives.
        model.leftPanel.navigate(to: root.appendingPathComponent("sub"))
        try await waitForPanel(model.leftPanel)
        model.goParent()
        model.leftPanel.navigate(to: root.appendingPathComponent("other"))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.appendingPathComponent("other").standardizedFileURL)
        XCTAssertTrue(model.leftPanel.selection.isEmpty)
        model.goParent()
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.selectedEntries.map(\.name), ["other"])
    }

    func testParentKeyDoesNothingAtTheRoot() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let model = try await loadedModel(at: URL(fileURLWithPath: "/"))
        let (window, _, _, _) = keyWindow()
        XCTAssertFalse(model.leftPanel.canGoParent)
        XCTAssertFalse(MainView.handleKeyEvent(try commandUp, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.leftPanel.directory.path, "/")
        XCTAssertFalse(model.leftPanel.isLoading)
    }

    // MARK: ⌘↓

    func testCommandDownOpensLikeReturn() async throws {
        let root = try folderFixture(["sub"])
        let model = try await loadedModel(at: root)
        let (window, _, textField, _) = keyWindow()
        let sub = root.appendingPathComponent("sub").standardizedFileURL
        model.leftPanel.selection = [sub.path]
        XCTAssertEqual(model.leftPanel.selectedEntries.map(\.name), ["sub"])

        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertFalse(MainView.handleKeyEvent(try commandDown, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL, "A text field keeps ⌘↓")

        XCTAssertTrue(window.makeFirstResponder(window.contentView?.subviews.first { $0 is NSTableView }))
        XCTAssertTrue(MainView.handleKeyEvent(try commandDown, model: model, keyWindow: window, toggleTerminal: {}))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, sub)

        model.leftPanel.setParentRowSelected(true)
        XCTAssertTrue(MainView.handleKeyEvent(try commandDown, model: model, keyWindow: window, toggleTerminal: {}))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL, "⌘↓ on \"..\" goes up like Return")
    }

    // MARK: ⌘⌫

    func testCommandDeleteMovesToTheTrashExactlyLikeF8() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("first.txt"), second = root.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let model = try await loadedModel(at: root, calls: isolatedTrashCalls())
        let (window, table, textField, terminal) = keyWindow()

        // Nothing selected: neither key asks anything.
        XCTAssertFalse(MainView.handleKeyEvent(try commandDelete, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertTrue(MainView.handleKeyEvent(try f8, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertFalse(model.showTrashConfirmation)

        model.leftPanel.selection = [first.standardizedFileURL.path]
        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertFalse(MainView.handleKeyEvent(try commandDelete, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertFalse(MainView.handleKeyEvent(try commandDelete, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertTrue(window.makeFirstResponder(table))
        model.showSearchSheet = true
        XCTAssertFalse(MainView.handleKeyEvent(try commandDelete, model: model, keyWindow: window, toggleTerminal: {}))
        model.showSearchSheet = false
        XCTAssertFalse(model.showTrashConfirmation, "Text fields, the terminal and sheets keep ⌘⌫")

        XCTAssertTrue(MainView.handleKeyEvent(try f8, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertTrue(model.showTrashConfirmation)
        let f8Summary = model.localTrashConfirmationSummary
        model.cancelTrashConfirmation()
        XCTAssertFalse(model.showTrashConfirmation)

        // The live filter is open with the list focused: ⌘⌫ still moves the selection to the Trash.
        model.leftPanel.typeIntoQuickSearch("first")
        XCTAssertTrue(model.leftPanel.isLiveFilterActive)
        XCTAssertTrue(MainView.handleKeyEvent(try commandDelete, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertTrue(model.showTrashConfirmation)
        XCTAssertEqual(model.leftPanel.quickSearchQuery, "first", "⌘⌫ does not edit the filter")
        XCTAssertEqual(model.localTrashConfirmationSummary, f8Summary, "⌘⌫ asks the same question as F8")
        model.confirmTrash()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(model.history.nextDescription, L10n.string("undo.trashItems", 1))
    }

    // MARK: Focus

    func testFinderKeysFallThroughInTextFieldsTheTerminalAndSheets() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let root = try folderFixture(["sub"])
        try Data("file".utf8).write(to: root.appendingPathComponent("file.txt"))
        let start = root.appendingPathComponent("sub")
        let model = try await loadedModel(at: root)
        model.leftPanel.navigate(to: start)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.goBack()
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [root.appendingPathComponent("file.txt").standardizedFileURL.path]
        let (window, _, textField, terminal) = keyWindow()
        let events = try [
            commandUp, commandDown, commandDelete,
            keyEvent(33, .command, "["), keyEvent(30, .command, "]"), keyEvent(4, [.command, .shift], "h"),
            keyEvent(34, .command, "i"), keyEvent(47, [.command, .shift], "."), keyEvent(8, [.command, .option], "c")
        ]
        for responder in [textField, terminal] {
            XCTAssertTrue(window.makeFirstResponder(responder))
            for event in events {
                XCTAssertFalse(MainView.handleKeyEvent(event, model: model, keyWindow: window, toggleTerminal: {}),
                               "\(event.keyCode) in \(type(of: responder))")
            }
        }
        XCTAssertTrue(window.makeFirstResponder(window.contentView?.subviews.first { $0 is NSTableView }))
        model.showSearchSheet = true
        for event in events {
            XCTAssertFalse(MainView.handleKeyEvent(event, model: model, keyWindow: window, toggleTerminal: {}), "\(event.keyCode) in a sheet")
        }
        model.showSearchSheet = false
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL)
        XCTAssertFalse(model.leftPanel.isLoading)
        XCTAssertFalse(model.showHiddenLocalFiles)
        XCTAssertNil(model.itemInformationPresentation)
        XCTAssertFalse(model.showTrashConfirmation)
    }

    // MARK: The other Finder keys use the menu's actions

    func testFinderKeysCallTheMenuActions() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let root = try folderFixture(["sub"])
        let file = root.appendingPathComponent("file.txt")
        try Data("file".utf8).write(to: file)
        let model = try await loadedModel(at: root)
        let (window, _, _, _) = keyWindow()
        func press(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, _ characters: String) throws -> Bool {
            MainView.handleKeyEvent(try keyEvent(keyCode, modifiers, characters), model: model, keyWindow: window, toggleTerminal: {})
        }

        // ⇧⌘. switches the same setting as View > Show Hidden Local Files.
        XCTAssertFalse(model.showHiddenLocalFiles)
        XCTAssertTrue(try press(47, [.command, .shift], "."))
        XCTAssertTrue(model.showHiddenLocalFiles)
        XCTAssertTrue(model.leftPanel.showHiddenLocalFiles)
        try await waitForPanel(model.leftPanel)
        XCTAssertTrue(try press(47, [.command, .shift], "."))
        XCTAssertFalse(model.showHiddenLocalFiles)
        try await waitForPanel(model.leftPanel)

        // ⌘I: Get Item Info for the selection.
        model.leftPanel.selection = [file.standardizedFileURL.path]
        XCTAssertTrue(try press(34, .command, "i"))
        XCTAssertEqual(model.itemInformationPresentation?.url, file.standardizedFileURL)
        model.itemInformationPresentation = nil

        // ⌘[ and ⌘]: Back and Forward.
        model.leftPanel.navigate(to: root.appendingPathComponent("sub"))
        try await waitForPanel(model.leftPanel)
        XCTAssertTrue(try press(33, .command, "["))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.standardizedFileURL)
        XCTAssertTrue(try press(30, .command, "]"))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, root.appendingPathComponent("sub").standardizedFileURL)
        XCTAssertFalse(try press(30, .command, "]"), "Without forward history the key falls through")

        // ⇧⌘H: Home.
        XCTAssertTrue(try press(4, [.command, .shift], "h"))
        try await waitForPanel(model.leftPanel)
        XCTAssertEqual(model.leftPanel.directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
    }

    func testCopyPathSharesTheContextMenuFunction() async throws {
        let saved = savedShortcutAssignments()
        defer { restoreShortcutAssignments(saved) }
        AppShortcuts.shared.restoreDefaults()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RangeCommanderTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let root = try folderFixture(["sub"])
        let file = root.appendingPathComponent("file.txt")
        try Data("file".utf8).write(to: file)
        let model = try await loadedModel(at: root, pasteboard: pasteboard)
        let (window, _, textField, _) = keyWindow()
        let optionCommandC = try keyEvent(8, [.command, .option], "c")

        pasteboard.clearContents()
        pasteboard.setString("untouched", forType: .string)
        XCTAssertFalse(model.canCopySelectedPaths(in: model.leftPanel))
        XCTAssertFalse(MainView.handleKeyEvent(optionCommandC, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(pasteboard.string(forType: .string), "untouched")

        let sub = root.appendingPathComponent("sub").standardizedFileURL
        model.leftPanel.selection = [file.standardizedFileURL.path, sub.path]
        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertFalse(MainView.handleKeyEvent(optionCommandC, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(pasteboard.string(forType: .string), "untouched")

        XCTAssertTrue(window.makeFirstResponder(window.contentView?.subviews.first { $0 is NSTableView }))
        XCTAssertTrue(MainView.handleKeyEvent(optionCommandC, model: model, keyWindow: window, toggleTerminal: {}))
        let expected = model.leftPanel.selectedEntries.map(\.url.path).joined(separator: "\n")
        XCTAssertEqual(pasteboard.string(forType: .string), expected)
        XCTAssertEqual(Set(expected.components(separatedBy: "\n")), [sub.path, file.standardizedFileURL.path])

        pasteboard.clearContents()
        model.copySelectedPaths(in: model.leftPanel)
        XCTAssertEqual(pasteboard.string(forType: .string), expected, "The context menu uses the same function")
    }

    /// A command's own key obeys the focus rules; a menu choice (mouse, menu navigation,
    /// VoiceOver) runs the command as it did before it could have a key, except under a sheet.
    func testMenuChoiceRunsTheCommandWhileOnlyItsKeyObeysFocus() {
        typealias Invocation = AppShortcuts.MenuInvocation
        XCTAssertEqual(AppShortcuts.menuInvocation(isOwnKeyEquivalent: true, canInvoke: true, modalPresented: false), Invocation.perform)
        XCTAssertEqual(AppShortcuts.menuInvocation(isOwnKeyEquivalent: true, canInvoke: false, modalPresented: false), Invocation.returnKeyToResponder,
                       "A text field or the terminal keeps the command's key")
        XCTAssertEqual(AppShortcuts.menuInvocation(isOwnKeyEquivalent: false, canInvoke: false, modalPresented: false), Invocation.perform,
                       "A mouse choice works while the path field or the terminal has focus")
        XCTAssertEqual(AppShortcuts.menuInvocation(isOwnKeyEquivalent: false, canInvoke: false, modalPresented: true), Invocation.ignore)
    }
}
