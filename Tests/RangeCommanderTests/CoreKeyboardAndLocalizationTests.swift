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
    func testCloseTabShortcutClosesActivePanelTabThenWindow() {
        final class CloseTrackingWindow: NSWindow {
            var closeRequests = 0
            override func performClose(_ sender: Any?) { closeRequests += 1 }
        }
        _ = NSApplication.shared
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let window = CloseTrackingWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main")
        let originalLeftID = model.leftPanel.id
        let rightID = model.rightPanel.id
        model.createTab(in: .left)
        model.closeActiveTabOrWindow(in: window)
        XCTAssertEqual(model.leftTabs.map(\.id), [originalLeftID])
        XCTAssertEqual(model.rightPanel.id, rightID)
        XCTAssertEqual(window.closeRequests, 0)

        model.closeActiveTabOrWindow(in: window)
        XCTAssertEqual(window.closeRequests, 1)
        XCTAssertEqual(model.leftPanel.id, originalLeftID, "Closing the window must not replace its last tab")

        model.showSearchSheet = true
        model.closeActiveTabOrWindow(in: window)
        XCTAssertEqual(window.closeRequests, 1)
        model.showSearchSheet = false
        window.identifier = NSUserInterfaceItemIdentifier("help")
        model.closeActiveTabOrWindow(in: window)
        XCTAssertEqual(window.closeRequests, 1)
    }

    func testCloseAndEmptyUndoMenuBindingsUseCustomizableCommands() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let menu = NSMenu()
        let nativeClose = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        nativeClose.keyEquivalentModifierMask = .command
        let closeTab = NSMenuItem(title: L10n.string("tabs.closeActive"), action: nil, keyEquivalent: "")
        let undo = NSMenuItem(title: L10n.string("action.undo.empty"), action: nil, keyEquivalent: "")
        [nativeClose, closeTab, undo].forEach(menu.addItem)
        registry.bindMenuItems(in: menu)
        XCTAssertEqual(nativeClose.keyEquivalent, "")
        registry.bindMenuItems(in: menu, mainWindowFocused: false)
        XCTAssertEqual(nativeClose.keyEquivalent, "w", "Help and Settings keep the native window-close shortcut")
        XCTAssertEqual(nativeClose.keyEquivalentModifierMask, .command)
        XCTAssertEqual(closeTab.keyEquivalent, "", "An auxiliary window must not dispatch the tab command")
        registry.bindMenuItems(in: menu, mainWindowFocused: true)
        XCTAssertEqual(closeTab.keyEquivalent, registry.shortcut(.closeTab)?.nsMenuItemKeyEquivalent ?? "")
        XCTAssertEqual(undo.keyEquivalent, registry.shortcut(.undo)?.nsMenuItemKeyEquivalent ?? "")
        XCTAssertEqual(L10n.string("action.undo.empty", locale: Locale(identifier: "cs")), "Vrátit")
        XCTAssertEqual(L10n.string("action.undo.empty", locale: Locale(identifier: "en")), "Undo")
    }

    func testCloseTabRecorderAllowsNativeCloseButRejectsOtherMenuConflicts() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        menu.items[0].keyEquivalentModifierMask = .command
        XCTAssertEqual(registry.validate(.init(.w, modifiers: .command), for: .closeTab, menu: menu), .allow)
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        menu.addItem(quit)
        if case .allow = registry.validate(.init(.q, modifiers: .command), for: .closeTab, menu: menu) {
            XCTFail("Only the native Close Window conflict may be shared")
        }
    }

    @MainActor
    func testCustomShortcutAssignmentDispatchAndConflicts() throws {
        _ = NSApplication.shared
        let pilot = AppShortcuts.shared
        let saved = AppShortcuts.Command.allCases.map { ($0, pilot.shortcut($0)) }
        defer { for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) } }
        pilot.restoreDefaults()
        let custom = KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])
        XCTAssertEqual(pilot.validate(custom, for: .newTab), .allow)
        KeyboardShortcuts.setShortcut(custom, for: AppShortcuts.Command.newTab.name)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "J", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
        XCTAssertEqual(pilot.command(for: event), .newTab)
        XCTAssertEqual(pilot.shortcut(.newTab), custom)
        XCTAssertNotNil(pilot.shortcut(.newTab)?.toSwiftUI)
        if case .allow = pilot.validate(custom, for: .refresh) { XCTFail("Duplicate assignment was accepted") }
        if case .allow = pilot.validate(.init(.c, modifiers: .command), for: .refresh) { XCTFail("Text shortcut was accepted") }
        if case .allow = pilot.validate(.init(.w, modifiers: .command), for: .refresh) { XCTFail("Close-tab collision was accepted") }
        XCTAssertFalse(KeyboardShortcuts.isEnabled(for: AppShortcuts.Command.newTab.name))
        pilot.restoreDefaults()
        XCTAssertEqual(pilot.shortcut(.newTab), .init(.t, modifiers: .command))
        XCTAssertEqual(pilot.shortcut(.refresh), .init(.r, modifiers: .command))
    }

    /// Puts back the exact stored shortcut values and the prompt after the test (#240).
    @MainActor
    private func isolateShortcutSettings() -> Bool {
        // `swift test` keeps its own defaults domain; never run against the app's settings.
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.milan.RangeCommander") != true else {
            XCTFail("Shortcut tests must not run inside Range Commander's own defaults domain")
            return false
        }
        let keys = AppShortcuts.Command.allCases.map { "KeyboardShortcuts_rc-" + $0.rawValue }
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        let prompt = AppModel.runPrompt
        addTeardownBlock { @MainActor in
            AppModel.runPrompt = prompt
            for (key, value) in zip(keys, saved) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            AppShortcuts.shared.objectWillChange.send()
        }
        return true
    }

    @MainActor
    func testRestoreAllShortcutsAsksAndCancelKeepsCustomAssignments() throws {
        _ = NSApplication.shared
        guard isolateShortcutSettings() else { return }
        let registry = AppShortcuts.shared
        registry.restoreDefaults()
        XCTAssertFalse(registry.hasCustomShortcuts, "Nothing to restore: the button is disabled")
        let newTab = KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])
        let swap = KeyboardShortcuts.Shortcut(.k, modifiers: [.command, .shift])
        XCTAssertEqual(registry.validate(newTab, for: .newTab), .allow)
        KeyboardShortcuts.setShortcut(newTab, for: AppShortcuts.Command.newTab.name)
        XCTAssertEqual(registry.validate(swap, for: .swapPanels), .allow)
        KeyboardShortcuts.setShortcut(swap, for: AppShortcuts.Command.swapPanels.name)
        XCTAssertTrue(registry.hasCustomShortcuts)

        var alerts: [NSAlert] = []
        for answer in [NSApplication.ModalResponse.alertFirstButtonReturn, .cancel] {
            AppModel.runPrompt = { alerts.append($0); return answer }
            XCTAssertFalse(registry.confirmAndRestoreDefaults())
            XCTAssertEqual(registry.shortcut(.newTab), newTab, "Cancel must keep custom shortcuts")
            XCTAssertEqual(registry.shortcut(.swapPanels), swap, "Cancel must keep custom shortcuts")
        }
        XCTAssertEqual(alerts.count, 2, "Restoring every shortcut always asks first")
        let alert = try XCTUnwrap(alerts.first)
        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.messageText, L10n.string("settings.shortcuts.resetAll.title"))
        XCTAssertEqual(alert.informativeText, L10n.string("settings.shortcuts.resetAll.message"))
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.string("dialog.cancel"), L10n.string("settings.shortcuts.resetAll.action")])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return must cancel")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "")
        XCTAssertEqual(alert.buttons.last?.hasDestructiveAction, true)

        AppModel.runPrompt = { _ in .alertSecondButtonReturn }
        XCTAssertTrue(registry.confirmAndRestoreDefaults())
        for command in AppShortcuts.Command.allCases {
            XCTAssertEqual(registry.shortcut(command), command.defaultShortcut, "\(command)")
        }
        XCTAssertFalse(registry.hasCustomShortcuts)
    }

    @MainActor
    func testRestoringOneShortcutKeepsOthersAndNeverDuplicatesAKey() {
        _ = NSApplication.shared
        guard isolateShortcutSettings() else { return }
        AppModel.runPrompt = { _ in XCTFail("Restoring one shortcut must not ask"); return .cancel }
        let registry = AppShortcuts.shared
        registry.restoreDefaults()
        let custom = KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])
        let swap = KeyboardShortcuts.Shortcut(.k, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(custom, for: AppShortcuts.Command.newTab.name)
        KeyboardShortcuts.setShortcut(swap, for: AppShortcuts.Command.swapPanels.name)
        XCTAssertFalse(registry.canRestoreDefault(.refresh), "An unchanged command has nothing to restore")
        XCTAssertTrue(registry.canRestoreDefault(.newTab))
        registry.restoreDefault(.newTab)
        XCTAssertEqual(registry.shortcut(.newTab), .init(.t, modifiers: .command))
        XCTAssertFalse(registry.isCustomized(.newTab))
        XCTAssertEqual(registry.shortcut(.swapPanels), swap, "Other custom shortcuts stay")

        // Refresh took New Tab's free default; New Tab must not take it back as a duplicate.
        KeyboardShortcuts.setShortcut(custom, for: AppShortcuts.Command.newTab.name)
        KeyboardShortcuts.setShortcut(.init(.t, modifiers: .command), for: AppShortcuts.Command.refresh.name)
        XCTAssertEqual(registry.restoreDefaultConflict(.newTab), L10n.string("settings.shortcuts.conflict"))
        XCTAssertFalse(registry.canRestoreDefault(.newTab))
        registry.restoreDefault(.newTab)
        XCTAssertEqual(registry.shortcut(.newTab), custom)
        XCTAssertEqual(registry.shortcut(.refresh), .init(.t, modifiers: .command))

        // A command without a default key goes back to having none.
        XCTAssertTrue(registry.canRestoreDefault(.swapPanels))
        registry.restoreDefault(.swapPanels)
        XCTAssertNil(registry.shortcut(.swapPanels))
        XCTAssertFalse(registry.isCustomized(.swapPanels))
    }

    @MainActor
    func testShortcutDefaultsAndContextProtection() {
        // Commands without a default key are assignable only (#202).
        let defaults = AppShortcuts.Command.allCases.compactMap(\.defaultShortcut)
        XCTAssertEqual(Set(defaults).count, defaults.count)
        for shortcut in defaults {
            XCTAssertNotNil(shortcut.toSwiftUI)
            let menu = NSMenuItem(title: "Test", action: nil, keyEquivalent: "")
            menu.setShortcut(shortcut)
            XCTAssertEqual(menu.keyEquivalent, shortcut.nsMenuItemKeyEquivalent)
            XCTAssertEqual(menu.keyEquivalentModifierMask, shortcut.modifiers)
        }
        XCTAssertFalse(AppShortcuts.contextAllows(.undo, textInputFocused: true, terminalFocused: false, modalPresented: false))
        XCTAssertFalse(AppShortcuts.contextAllows(.newTab, textInputFocused: false, terminalFocused: false, modalPresented: true))
        XCTAssertTrue(AppShortcuts.contextAllows(.toggleTerminal, textInputFocused: false, terminalFocused: true, modalPresented: false))
        XCTAssertFalse(AppShortcuts.contextAllows(.toggleTerminal, textInputFocused: false, terminalFocused: true, modalPresented: true))
        XCTAssertFalse(AppShortcuts.contextAllows(.copy, textInputFocused: false, terminalFocused: true, modalPresented: false))
        XCTAssertTrue(AppShortcuts.contextAllows(.closeTab, textInputFocused: true, terminalFocused: false, modalPresented: false))
    }

    @MainActor
    func testViewAndTabShortcutMenuBindingsFollowAssignments() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        for command in [AppShortcuts.Command.viewList, .viewIcons, .previousTab, .nextTab] {
            let original = registry.shortcut(command)
            defer { KeyboardShortcuts.setShortcut(original, for: command.name) }
            let item = NSMenuItem(title: L10n.string(command.titleKey), action: nil, keyEquivalent: "")
            let menu = NSMenu()
            menu.addItem(item)
            for assignment in [try XCTUnwrap(command.defaultShortcut), KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])] {
                KeyboardShortcuts.setShortcut(assignment, for: command.name)
                registry.bindMenuItems(in: menu)
                XCTAssertEqual(item.keyEquivalent, assignment.nsMenuItemKeyEquivalent)
                XCTAssertEqual(item.keyEquivalentModifierMask, assignment.modifiers)
                XCTAssertEqual(registry.shortcut(command)?.description, assignment.description)
            }
        }
    }

    @MainActor
    func testEveryCommandKeepsDefaultCustomAndUnassignedMenuBindings() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = AppShortcuts.Command.allCases.map { ($0, registry.shortcut($0)) }
        defer {
            for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) }
        }
        for command in AppShortcuts.Command.allCases {
            let menu = NSMenu()
            let parent = NSMenuItem(title: "File or Go", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            parent.submenu = submenu
            menu.addItem(parent)
            let textDelete = NSMenuItem(title: L10n.string("ftp.delete.confirmAction"), action: #selector(NSText.delete(_:)), keyEquivalent: "")
            menu.addItem(textDelete)
            let titles = command == .undo
                ? [L10n.string("action.undo.empty"), L10n.string("action.undo", "fixture")]
                : command.menuTitleKeys.map { L10n.string($0) }
            for title in titles {
                submenu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
            for assignment in [command.defaultShortcut, KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift]), nil] {
                KeyboardShortcuts.setShortcut(assignment, for: command.name)
                registry.bindMenuItems(in: menu)
                XCTAssertEqual(textDelete.keyEquivalent, "", "Native text Delete must not acquire the remote Trash shortcut")
                for item in submenu.items {
                    XCTAssertEqual(item.keyEquivalent, assignment?.nsMenuItemKeyEquivalent ?? "", "\(command): \(item.title)")
                    if let assignment { XCTAssertEqual(item.keyEquivalentModifierMask, assignment.modifiers) }
                }
            }
        }
        XCTAssertEqual(L10n.string("menu.go", locale: Locale(identifier: "cs")), "Přejít")
        XCTAssertEqual(L10n.string("menu.go", locale: Locale(identifier: "en")), "Go")
    }

    @MainActor
    func testMenuBindingReflectsCustomShortcut() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let command = AppShortcuts.Command.newTab
        let original = registry.shortcut(command)
        defer {
            KeyboardShortcuts.setShortcut(original, for: command.name)
            registry.objectWillChange.send()
        }
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.string(command.titleKey), action: nil, keyEquivalent: "")
        menu.addItem(item)
        registry.bindMenuItems(in: menu)

        let custom = KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(custom, for: command.name)
        registry.bindMenuItems(in: menu)
        registry.objectWillChange.send()
        XCTAssertEqual(item.keyEquivalent, custom.nsMenuItemKeyEquivalent)
        XCTAssertEqual(item.keyEquivalentModifierMask, custom.modifiers)
    }

    @MainActor
    func testFunctionBarLabelsFollowCustomAndUnassignedShortcutsIncludingRename() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let command = AppShortcuts.Command.rename
        let original = registry.shortcut(command)
        defer { KeyboardShortcuts.setShortcut(original, for: command.name) }
        KeyboardShortcuts.setShortcut(command.defaultShortcut, for: command.name)
        XCTAssertEqual(registry.displayLabel(command), "F2")
        let custom = KeyboardShortcuts.Shortcut(.j, modifiers: [.command, .shift])
        KeyboardShortcuts.setShortcut(custom, for: command.name)
        XCTAssertEqual(registry.displayLabel(command), custom.description)
        let menu = NSMenu()
        let item = NSMenuItem(title: L10n.string(command.titleKey), action: nil, keyEquivalent: "")
        menu.addItem(item)
        registry.bindMenuItems(in: menu)
        XCTAssertEqual(item.keyEquivalent, custom.nsMenuItemKeyEquivalent)
        XCTAssertEqual(item.keyEquivalentModifierMask, custom.modifiers)
        KeyboardShortcuts.setShortcut(nil, for: command.name)
        XCTAssertEqual(registry.displayLabel(command), L10n.string("help.shortcut.unassigned"))
        XCTAssertEqual(L10n.string("settings.showFunctionKeyBar", locale: Locale(identifier: "cs")), "Zobrazit lištu funkčních kláves")
        XCTAssertEqual(L10n.string("settings.showFunctionKeyBar", locale: Locale(identifier: "en")), "Show function-key bar")
    }

    @MainActor
    func testFunctionBarNewRenameDefaultPreservesPreviouslyCustomizedF2() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = AppShortcuts.Command.allCases.map { ($0, registry.shortcut($0)) }
        defer { for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) } }
        let custom = KeyboardShortcuts.Shortcut(.f2)
        KeyboardShortcuts.setShortcut(custom, for: AppShortcuts.Command.copy.name)
        // Simulate upgrading preferences from before Rename was configurable.
        UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_rc-rename")
        XCTAssertNil(registry.shortcut(.rename))
        XCTAssertEqual(registry.shortcut(.copy), custom)
        XCTAssertEqual(registry.displayLabel(.copy), "F2")
        XCTAssertEqual(registry.displayLabel(.rename), L10n.string("help.shortcut.unassigned"))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{F705}", charactersIgnoringModifiers: "\u{F705}",
            isARepeat: false, keyCode: 120))
        XCTAssertEqual(registry.command(for: event), .copy)
        registry.restoreDefaults()
        XCTAssertEqual(registry.shortcut(.copy), AppShortcuts.Command.copy.defaultShortcut)
        XCTAssertEqual(registry.shortcut(.rename), custom)
    }

    @MainActor
    func testEditDefaultPreservesExistingF4Binding() throws {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = AppShortcuts.Command.allCases.map { ($0, registry.shortcut($0)) }
        defer { for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) } }
        let f4 = KeyboardShortcuts.Shortcut(.f4)
        KeyboardShortcuts.setShortcut(f4, for: AppShortcuts.Command.copy.name)
        UserDefaults.standard.removeObject(forKey: "KeyboardShortcuts_rc-edit")
        XCTAssertNil(registry.shortcut(.edit))
        XCTAssertEqual(registry.shortcut(.copy), f4)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{F707}", charactersIgnoringModifiers: "\u{F707}",
            isARepeat: false, keyCode: 118))
        XCTAssertEqual(registry.command(for: event), .copy)
    }

    func testTabShortcutsAreBlockedWhileModalContentIsPresented() {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        XCTAssertFalse(model.hasBlockingModalPresentation)

        model.showSearchSheet = true
        XCTAssertTrue(model.hasBlockingModalPresentation)
        model.showSearchSheet = false

        model.errorMessage = "An operation needs attention"
        XCTAssertTrue(model.hasBlockingModalPresentation)
        model.errorMessage = nil
        XCTAssertFalse(model.hasBlockingModalPresentation)
    }

    func testMainShellLocalizationHasEnglishAndCzechValues() {
        XCTAssertEqual(L10n.string("menu.tools", locale: Locale(identifier: "en")), "Tools")
        XCTAssertNotEqual(L10n.string("menu.tools", locale: Locale(identifier: "cs")), "menu.tools")
        XCTAssertNotEqual(L10n.string("menu.tools", locale: Locale(identifier: "cs")), L10n.string("menu.tools", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("action.copy", locale: Locale(identifier: "en"), "Right"), "Copy → Right")
        XCTAssertNotEqual(L10n.string("action.copy", locale: Locale(identifier: "cs"), "Right"), "action.copy")
        XCTAssertTrue(L10n.string("action.copy", locale: Locale(identifier: "cs"), "Right").hasSuffix("→ Right"))
        XCTAssertEqual(L10n.string("status.readOnly", locale: Locale(identifier: "en")), "Read-only")
        XCTAssertNotEqual(L10n.string("status.readOnly", locale: Locale(identifier: "cs")), "status.readOnly")
        XCTAssertNotEqual(L10n.string("status.readOnly", locale: Locale(identifier: "cs")), L10n.string("status.readOnly", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("status.smbReadOnly", locale: Locale(identifier: "en")), "The SMB panel is read-only")
        XCTAssertNotEqual(L10n.string("status.smbReadOnly", locale: Locale(identifier: "cs")), "status.smbReadOnly")
        XCTAssertNotEqual(L10n.string("status.smbReadOnly", locale: Locale(identifier: "cs")), L10n.string("status.smbReadOnly", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("status.ftpCapabilities.short", locale: Locale(identifier: "en")), "FTP/FTPS: copy · rename · delete")
        XCTAssertNotEqual(L10n.string("status.ftpCapabilities.short", locale: Locale(identifier: "cs")), "status.ftpCapabilities.short")
        XCTAssertNotEqual(L10n.string("status.ftpCapabilities.short", locale: Locale(identifier: "cs")), L10n.string("status.ftpCapabilities.short", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("favorites.addCurrent", locale: Locale(identifier: "en")), "Add Current Folder")
        XCTAssertNotEqual(L10n.string("favorites.addCurrent", locale: Locale(identifier: "cs")), "favorites.addCurrent")
        XCTAssertNotEqual(L10n.string("favorites.addCurrent", locale: Locale(identifier: "cs")), L10n.string("favorites.addCurrent", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("favorites.empty", locale: Locale(identifier: "en")), "No favorite folders")
        XCTAssertNotEqual(L10n.string("favorites.empty", locale: Locale(identifier: "cs")), "favorites.empty")
        XCTAssertNotEqual(L10n.string("favorites.empty", locale: Locale(identifier: "cs")), L10n.string("favorites.empty", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("favorites.title", locale: Locale(identifier: "en")), "Favorite Folders")
        XCTAssertNotEqual(L10n.string("favorites.title", locale: Locale(identifier: "cs")), "favorites.title")
        XCTAssertNotEqual(L10n.string("favorites.title", locale: Locale(identifier: "cs")), L10n.string("favorites.title", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("favorites.remove", locale: Locale(identifier: "en"), "Projects"), "Remove Projects")
        XCTAssertNotEqual(L10n.string("favorites.remove", locale: Locale(identifier: "cs"), "Projects"), "favorites.remove")
        XCTAssertTrue(L10n.string("favorites.remove", locale: Locale(identifier: "cs"), "Projects").contains("Projects"))
        XCTAssertEqual(L10n.string("favorites.openFailed", locale: Locale(identifier: "en"), "/tmp/Projects"), "Could not open folder: /tmp/Projects")
        XCTAssertNotEqual(L10n.string("favorites.openFailed", locale: Locale(identifier: "cs"), "/tmp/Projects"), "favorites.openFailed")
        XCTAssertTrue(L10n.string("favorites.openFailed", locale: Locale(identifier: "cs"), "/tmp/Projects").contains("/tmp/Projects"))
        XCTAssertEqual(L10n.string("tabs.new", locale: Locale(identifier: "en")), "New Tab")
        XCTAssertNotEqual(L10n.string("tabs.new", locale: Locale(identifier: "cs")), "tabs.new")
        XCTAssertNotEqual(L10n.string("tabs.new", locale: Locale(identifier: "cs")), L10n.string("tabs.new", locale: Locale(identifier: "en")))
        XCTAssertEqual(L10n.string("tabs.close", locale: Locale(identifier: "en"), "Work"), "Close Work")
        XCTAssertNotEqual(L10n.string("tabs.close", locale: Locale(identifier: "cs"), "Work"), "tabs.close")
        XCTAssertTrue(L10n.string("tabs.close", locale: Locale(identifier: "cs"), "Work").contains("Work"))
    }

    func testAppHelpCopyIsLocalizedForEnglishAndCzech() {
        let keys = [
            "help.window.title", "help.menu.open", "help.intro",
            "help.panels.title", "help.panels.body",
            "help.tabs.title", "help.tabs.body",
            "help.find.title", "help.find.body",
            "help.operations.title", "help.operations.body",
            "help.archivesConnections.title"
        ]

        for key in keys {
            let english = L10n.string(key, locale: Locale(identifier: "en"))
            let czech = L10n.string(key, locale: Locale(identifier: "cs"))
            XCTAssertNotEqual(english, key, "Missing English help copy for \(key)")
            XCTAssertNotEqual(czech, key, "Missing Czech help copy for \(key)")
            XCTAssertNotEqual(english, czech, "Help copy should be translated for \(key)")
        }
        // The archives body takes the format list argument, so it is rendered like the Help window does.
        let english = AppHelpView.body(for: "archivesConnections", locale: Locale(identifier: "en"))
        let czech = AppHelpView.body(for: "archivesConnections", locale: Locale(identifier: "cs"))
        XCTAssertNotEqual(english, "help.archivesConnections.body")
        XCTAssertNotEqual(czech, "help.archivesConnections.body")
        XCTAssertNotEqual(english, czech)
    }

    func testAppHelpMatchesChecksumMenuArchiveFormatsAndEscapeBehaviour() {
        for identifier in ["en", "cs"] {
            let locale = Locale(identifier: identifier)
            func firstBullet(_ section: String) -> String {
                AppHelpView.body(for: section, locale: locale).components(separatedBy: "\n").first ?? ""
            }

            // Every Create Archive Format field title, from the same source as the field (#244).
            let archives = AppHelpView.body(for: "archivesConnections", locale: locale)
            XCTAssertFalse(archives.contains("%"), "Leftover format specifier in \(identifier): \(archives)")
            XCTAssertTrue(archives.contains(ArchiveCreationNaming.formatListDescription(locale: locale)), archives)
            for format in ArchiveFormat.allCases {
                let title = ArchiveCreationNaming.title(for: format, locale: locale)
                XCTAssertFalse(title.hasPrefix("archive.create.format"), "Missing \(format) title in \(identifier)")
                XCTAssertTrue(archives.contains(title), "Help (\(identifier)) omits \(title): \(archives)")
            }

            // Compute Checksum… lives in the File menu and the item context menu, not in Tools.
            let checksum = firstBullet("metadata")
            let command = L10n.string("checksum.action", locale: locale).replacingOccurrences(of: "…", with: "")
            XCTAssertTrue(checksum.contains(command), "\(identifier): \(checksum)")
            XCTAssertTrue(checksum.contains(identifier == "cs" ? "Soubor" : "File"), "\(identifier): \(checksum)")
            // Czech declines the menu name ("v Nástrojích"), so compare its stem.
            let toolsStem = String(L10n.string("menu.tools", locale: locale).prefix(7))
            XCTAssertFalse(checksum.contains(toolsStem), "\(identifier): \(checksum)")

            // The name filter's Escape clears the text first, then hides the field.
            XCTAssertTrue(firstBullet("find").contains("Escape"), "\(identifier): \(firstBullet("find"))")

            // Quick View is named by its command title; Escape does not close it.
            let viewer = AppHelpView.body(for: "viewer", locale: locale)
            XCTAssertTrue(viewer.contains(L10n.string("quickView.action", locale: locale)), "\(identifier): \(viewer)")
        }
    }

    func testLocalizedItemAndFileCountsUsePluralCategories() {
        let czech = Locale(identifier: "cs")
        let english = Locale(identifier: "en")
        let counts: [Int64] = [0, 1, 2, 3, 4, 5]

        func normalizedCounts(_ outputs: [String]) -> [String] {
            zip(outputs, counts).map { output, count in
                XCTAssertTrue(output.contains(String(count)), output)
                return output.replacingOccurrences(of: String(count), with: "#")
            }
        }

        func assertCzechCardinalForms(_ outputs: [String], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(outputs.count, 6, file: file, line: line)
            XCTAssertEqual(outputs[0], outputs[5], file: file, line: line)
            XCTAssertEqual(outputs[2], outputs[3], file: file, line: line)
            XCTAssertEqual(outputs[3], outputs[4], file: file, line: line)
            XCTAssertNotEqual(outputs[1], outputs[2], file: file, line: line)
            XCTAssertNotEqual(outputs[2], outputs[0], file: file, line: line)
        }

        func assertCzechGenitiveCountForms(_ outputs: [String], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(outputs.count, 6, file: file, line: line)
            for index in [2, 3, 4, 5] {
                XCTAssertEqual(outputs[index], outputs[0], file: file, line: line)
            }
            XCTAssertNotEqual(outputs[1], outputs[0], file: file, line: line)
        }

        let itemContexts = ["status.items", "viewer.archive.count", "viewer.directory.count"]
        for key in itemContexts {
            let outputs = counts.map { L10n.string(key, locale: czech, $0) }
            assertCzechCardinalForms(normalizedCounts(outputs))
        }

        let fileContexts: [(String, (Int64) -> String)] = [
            ("folderCopy.previewSummary", { L10n.string("folderCopy.previewSummary", locale: czech, $0, "many bytes", Int64(9)) }),
            ("folderCopy.confirm.leftToRight", { L10n.string("folderCopy.confirm.leftToRight", locale: czech, $0) }),
            ("folderCopy.confirm.rightToLeft", { L10n.string("folderCopy.confirm.rightToLeft", locale: czech, $0) }),
            ("folderCopy.queued", { L10n.string("folderCopy.queued", locale: czech, $0) }),
            ("tar.copy.completed", { L10n.string("tar.copy.completed", locale: czech, $0) }),
            ("tar.copy.preview.summary", { L10n.string("tar.copy.preview.summary", locale: czech, $0, "many bytes") }),
            ("zip.copy.completed", { L10n.string("zip.copy.completed", locale: czech, $0) }),
            ("zip.copy.preview.summary", { L10n.string("zip.copy.preview.summary", locale: czech, $0, "many bytes") }),
        ]
        for (_, makeOutput) in fileContexts {
            assertCzechCardinalForms(normalizedCounts(counts.map(makeOutput)))
        }

        for key in ["tar.copy.progress.count", "zip.copy.progress.count"] {
            let outputs = counts.map { L10n.string(key, locale: czech, $0, $0) }
            assertCzechGenitiveCountForms(normalizedCounts(outputs))
        }

        let undoContexts = [
            "undo.copyItems", "undo.moveItems", "undo.trashItems", "undo.renameItems",
            "tar.copy.undo", "zip.copy.undo",
        ]
        for key in undoContexts {
            let outputs = counts.map { L10n.string(key, locale: czech, $0) }
            assertCzechCardinalForms(normalizedCounts(outputs))
        }

        let completedFileCounts = counts.map {
            L10n.string("folderCopy.completed", locale: czech, $0, Int64(9))
        }
        assertCzechCardinalForms(normalizedCounts(completedFileCounts))
        let completedItemCounts = counts.map {
            L10n.string("folderCopy.completed", locale: czech, Int64(9), $0)
        }
        assertCzechCardinalForms(normalizedCounts(completedItemCounts))

        let expectedEnglishItems = ["0 items", "1 item", "2 items", "3 items", "4 items", "5 items"]
        XCTAssertEqual(counts.map { L10n.string("status.items", locale: english, $0) }, expectedEnglishItems)
        let expectedEnglishFiles = ["0 files", "1 file", "2 files", "3 files", "4 files", "5 files"]
        XCTAssertEqual(
            counts.map { L10n.string("folderCopy.previewSummary", locale: english, $0, "many bytes", Int64(9)) },
            expectedEnglishFiles.map { "Copy: \($0), many bytes · Skipped: 9" }
        )
        XCTAssertEqual(
            counts.map { L10n.string("folderCopy.confirm.leftToRight", locale: english, $0) },
            expectedEnglishFiles.map { "Confirm copying left to right (\($0))" }
        )
        XCTAssertEqual(
            counts.map { L10n.string("undo.moveItems", locale: english, $0) },
            ["Move 0 items", "Move 1 item", "Move 2 items", "Move 3 items", "Move 4 items", "Move 5 items"]
        )
    }

    @MainActor
    func testTabKeySwitchesActivePanelAndRequestsTableFocusUnlessBlocked() throws {
        _ = NSApplication.shared
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let table = NSTableView()
        let textField = NSTextField()
        window.contentView?.addSubview(table)
        window.contentView?.addSubview(textField)
        XCTAssertTrue(window.makeFirstResponder(table))

        let tabEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))

        XCTAssertEqual(model.activePanel, .left)
        let rightFocusBefore = model.rightPanel.tableFocusRequest
        XCTAssertTrue(MainView.handleKeyEvent(tabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.activePanel, .right)
        XCTAssertNotEqual(model.rightPanel.tableFocusRequest, rightFocusBefore)

        let leftFocusBefore = model.leftPanel.tableFocusRequest
        XCTAssertTrue(MainView.handleKeyEvent(tabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.activePanel, .left)
        XCTAssertNotEqual(model.leftPanel.tableFocusRequest, leftFocusBefore)

        let shiftTabEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))
        XCTAssertFalse(MainView.handleKeyEvent(shiftTabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.activePanel, .left)

        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertFalse(MainView.handleKeyEvent(tabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.activePanel, .left)

        XCTAssertTrue(window.makeFirstResponder(table))
        model.showSearchSheet = true
        XCTAssertFalse(MainView.handleKeyEvent(tabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertEqual(model.activePanel, .left)
    }

    @MainActor
    func testDisabledUndoAndBatchRenameDoNotSwallowKeyEvents() throws {
        _ = NSApplication.shared
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let table = NSTableView()
        window.contentView?.addSubview(table)
        XCTAssertTrue(window.makeFirstResponder(table))

        let registry = AppShortcuts.shared
        let undoShortcut = try XCTUnwrap(registry.shortcut(.undo))
        let undoEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: undoShortcut.modifiers, timestamp: 0,
            windowNumber: 0, context: nil,
            characters: undoShortcut.nsMenuItemKeyEquivalent ?? "z",
            charactersIgnoringModifiers: undoShortcut.nsMenuItemKeyEquivalent ?? "z",
            isARepeat: false, keyCode: UInt16(undoShortcut.carbonKeyCode)
        ))
        XCTAssertFalse(model.history.canUndo)
        XCTAssertFalse(MainView.handleKeyEvent(undoEvent, model: model, keyWindow: window, toggleTerminal: {}))

        let batchRenameShortcut = try XCTUnwrap(registry.shortcut(.batchRename))
        let batchRenameEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: batchRenameShortcut.modifiers, timestamp: 0,
            windowNumber: 0, context: nil,
            characters: batchRenameShortcut.nsMenuItemKeyEquivalent ?? "b",
            charactersIgnoringModifiers: batchRenameShortcut.nsMenuItemKeyEquivalent ?? "b",
            isARepeat: false, keyCode: UInt16(batchRenameShortcut.carbonKeyCode)
        ))
        XCTAssertTrue(model.active.selectedEntries.isEmpty)
        XCTAssertFalse(MainView.handleKeyEvent(batchRenameEvent, model: model, keyWindow: window, toggleTerminal: {}))
    }

    @MainActor
    func testSingleWindowRemovesNewWindowCommandAndShortcut() throws {
        _ = NSApplication.shared
        XCTAssertFalse(AppShortcuts.Command.allCases.contains { $0.rawValue == "newWindow" })
        let cmdN = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "n", charactersIgnoringModifiers: "n",
            isARepeat: false, keyCode: 45
        ))
        XCTAssertNil(AppShortcuts.shared.command(for: cmdN))
    }
}
