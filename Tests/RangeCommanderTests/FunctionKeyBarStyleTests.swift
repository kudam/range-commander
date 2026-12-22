import AppKit
import SwiftTerm
import SwiftUI
import XCTest
import ZIPFoundation
@testable import RangeCommander

final class FunctionKeyBarStyleTests: XCTestCase {
    func testEnabledAppearanceIsUnchanged() {
        XCTAssertEqual(FunctionKeyButtonStyle.labelColor(isEnabled: true, colorScheme: .light), Color.black.opacity(0.9))
        XCTAssertEqual(FunctionKeyButtonStyle.labelColor(isEnabled: true, colorScheme: .dark), Color.white.opacity(1))
        XCTAssertEqual(FunctionKeyButtonStyle.backgroundOpacity(isEnabled: true, isPressed: false), 0.09)
        XCTAssertEqual(FunctionKeyButtonStyle.backgroundOpacity(isEnabled: true, isPressed: true), 0.18)
    }

    func testDisabledButtonUsesSystemDisabledTextColorInBothAppearances() {
        let disabled = Color(nsColor: .disabledControlTextColor)
        for scheme in [ColorScheme.light, .dark] {
            let label = FunctionKeyButtonStyle.labelColor(isEnabled: false, colorScheme: scheme)
            XCTAssertEqual(label, disabled, "\(scheme)")
            XCTAssertNotEqual(label, FunctionKeyButtonStyle.labelColor(isEnabled: true, colorScheme: scheme), "\(scheme)")
        }
    }

    func testDisabledButtonHasNoPressFeedbackAndALighterBackground() {
        let idle = FunctionKeyButtonStyle.backgroundOpacity(isEnabled: false, isPressed: false)
        XCTAssertEqual(FunctionKeyButtonStyle.backgroundOpacity(isEnabled: false, isPressed: true), idle)
        XCTAssertLessThan(idle, FunctionKeyButtonStyle.backgroundOpacity(isEnabled: true, isPressed: false))
    }
}

/// #247: the bar shows the current availability once the keys leave a text field. The bar is
/// hosted in an offscreen window that is never shown and gets no events.
@MainActor
final class FunctionKeyBarFocusTests: XCTestCase {
    private func setEnhancedUserInterface(_ enabled: Bool) {
        // The attribute has no typed setter; the selector avoids the deprecated declaration.
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                          with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }

    /// The enabled state of each bar button as the accessibility tree reports it.
    private func buttonStates(in element: NSObject) -> [String: Bool] {
        var states: [String: Bool] = [:]
        if element.responds(to: NSSelectorFromString("accessibilityIdentifier")),
           let identifier = element.value(forKey: "accessibilityIdentifier") as? String,
           identifier.hasPrefix("functionKeyBar."),
           let enabled = element.value(forKey: "accessibilityEnabled") as? Bool {
            states[String(identifier.dropFirst("functionKeyBar.".count))] = enabled
        }
        let children = element.responds(to: NSSelectorFromString("accessibilityChildren"))
            ? element.value(forKey: "accessibilityChildren") as? [NSObject] ?? [] : []
        for child in children { states.merge(buttonStates(in: child)) { $1 } }
        return states
    }

    private func wait(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    func testRenameViewerAndNewFolderAreEnabledAgainWhenTheCursorMovesAfterATextField() async throws {
        try await checkFocusReturn(movingTheCursor: true)
    }

    /// Only the first responder changes: no model state and no key window.
    func testEveryButtonIsEnabledAgainAsSoonAsTheFileListHasTheKeys() async throws {
        try await checkFocusReturn(movingTheCursor: false)
    }

    private func checkFocusReturn(movingTheCursor: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderFunctionKeyBarFocus-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = ["a.txt", "b.txt"].map { root.appendingPathComponent($0) }
        for file in files { try Data("fixture\n".utf8).write(to: file) }
        let defaults = try isolatedTestDefaults().defaults
        let shortcuts = AppShortcuts.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main")
        addTeardownBlock { @MainActor in
            shortcuts.keyWindow = { NSApp.keyWindow }
            self.setEnhancedUserInterface(false)
            window.contentView = nil
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        try await wait("the fixture folder") { !model.leftPanel.isLoading && model.leftPanel.entries.count == 2 }
        model.leftPanel.selection = [try FileEntry(url: files[0]).id]

        // A path field and a file list next to the bar, as in the main window.
        let field = NSTextField(frame: NSRect(x: 0, y: 160, width: 300, height: 24))
        let list = NSTableView(frame: NSRect(x: 320, y: 160, width: 300, height: 24))
        let bar = NSHostingView(rootView: FunctionKeyBar(model: model))
        bar.frame = NSRect(x: 0, y: 0, width: 900, height: 40)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 200))
        for view in [field, list, bar] as [NSView] { content.addSubview(view) }
        window.contentView = content
        setEnhancedUserInterface(true)
        shortcuts.keyWindow = { window }
        XCTAssertTrue(window.makeFirstResponder(list))
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)

        let watched = ["rename", "viewer", "newFolder"]
        try await wait("every button enabled in the file list") {
            let states = buttonStates(in: bar)
            return AppShortcuts.Command.functionBarCommands.allSatisfy { states[$0.rawValue] == true }
        }

        // The path field takes the keys, as after Edit Path; the active panel's state changes.
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(window.firstResponder is NSTextView)
        model.leftPanel.selection = [try FileEntry(url: files[1]).id]
        try await wait("every button disabled while the path field has the keys") {
            let states = buttonStates(in: bar)
            return AppShortcuts.Command.functionBarCommands.allSatisfy { states[$0.rawValue] == false }
        }

        // Return ends editing and the file list has the keys again; no window becomes key.
        XCTAssertTrue(window.makeFirstResponder(list))
        if movingTheCursor { model.leftPanel.selection = [try FileEntry(url: files[0]).id] }
        try await wait("F2, F3 and F7 enabled again in the file list") {
            let states = buttonStates(in: bar)
            return watched.allSatisfy { states[$0] == true }
        }
        let states = buttonStates(in: bar)
        XCTAssertEqual(watched.map { states[$0] }, [true, true, true], "\(states)")
        XCTAssertTrue(AppShortcuts.Command.functionBarCommands.allSatisfy { states[$0.rawValue] == true }, "\(states)")
    }
}

/// #253: Escape in the path field or the name filter, and entering an archive, give the keys
/// back to the panel's list. The main window is hosted in an offscreen window that is never
/// shown. Escape reaches a field as its `cancelOperation:` command; the only event is an arrow
/// key sent to the window's first responder, never a mouse or drag event.
@MainActor
final class PanelListFocusReturnTests: XCTestCase {
    private struct Host {
        let window: NSWindow
        let model: AppModel
        let left: URL
        let files: [URL]
    }

    private func wait(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderListFocus-\(name)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The main window with two text files in the left panel, the first one selected, and the
    /// left list holding the keys.
    private func hostMainWindow(activate: Bool = true, extraFiles: (URL) throws -> Void = { _ in }) async throws -> Host {
        _ = NSApplication.shared
        let left = try temporaryDirectory("left")
        let right = try temporaryDirectory("right")
        let files = ["a.txt", "b.txt"].map { left.appendingPathComponent($0) }
        for file in files { try Data("fixture\n".utf8).write(to: file) }
        for file in files { try Data("fixture\n".utf8).write(to: right.appendingPathComponent(file.lastPathComponent)) }
        try extraFiles(left)
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(left.path, forKey: "RangeCommander.panel.left.path")
        defaults.set(right.path, forKey: "RangeCommander.panel.right.path")
        let model = AppModel(userDefaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let main = NSHostingView(rootView: MainView().environment(model).defaultAppStorage(defaults))
        main.frame = content.bounds
        main.autoresizingMask = [.width, .height]
        content.addSubview(main)
        addTeardownBlock { @MainActor in
            window.contentView = nil
        }
        let host = Host(window: window, model: model, left: left, files: files)
        try await wait("both lists") { fileTable(.left, in: host) != nil && fileTable(.right, in: host) != nil }
        let count = try FileManager.default.contentsOfDirectory(atPath: left.path).count
        try await wait("the left fixture folder") {
            !model.leftPanel.isLoading && model.leftPanel.entries.count == count
        }
        guard activate else { return host }
        model.leftPanel.selection = [try FileEntry(url: files[0]).id]
        model.activate(.left)
        try await wait("the left list to have the keys") { listHasKeys(.left, in: host) }
        return host
    }

    private func fileTables(in view: NSView) -> [NSTableView] {
        if let table = view as? FileTableView.ContextFileTableView { return [table] }
        return view.subviews.flatMap { fileTables(in: $0) }
    }

    /// The panel's file list: the left one is the leftmost list in the window.
    private func fileTable(_ panel: PanelID, in host: Host) -> NSTableView? {
        guard let content = host.window.contentView else { return nil }
        let tables = fileTables(in: content).sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        guard tables.count == 2 else { return nil }
        return panel == .left ? tables[0] : tables[1]
    }

    private func listHasKeys(_ panel: PanelID, in host: Host) -> Bool {
        guard let table = fileTable(panel, in: host) else { return false }
        return host.window.firstResponder === table
    }

    private func fieldEditor(in host: Host) -> NSTextView? {
        host.window.firstResponder as? NSTextView
    }

    /// Escape as AppKit delivers it to the text field that is being edited.
    private func pressEscape(in host: Host) throws {
        let editor = try XCTUnwrap(fieldEditor(in: host), "A text field has the keys")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    }

    private func pressDownArrow(in host: Host) throws {
        try pressArrow(keyCode: 125, function: NSDownArrowFunctionKey, in: host)
    }

    private func pressArrow(keyCode: UInt16, function: Int, in host: Host) throws {
        let arrow = String(Character(try XCTUnwrap(UnicodeScalar(function))))
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
            windowNumber: host.window.windowNumber, context: nil, characters: arrow,
            charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: keyCode))
        host.window.sendEvent(event)
    }

    private func checkTabFocus(in host: Host, panel: PanelID = .left, after change: () -> Void) async throws {
        let old = fileTable(panel, in: host)
        change()
        let tab = host.model.activePanel(for: panel)
        try await wait("the replacement list") {
            guard let list = fileTable(panel, in: host) else { return false }
            return list !== old && !tab.isLoading && list.numberOfRows == 3
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(listHasKeys(panel == .left ? .right : .left, in: host))
        guard listHasKeys(panel, in: host) else {
            return XCTFail("The active panel's current list is not first responder")
        }
        let first = try FileEntry(url: tab.directory.appendingPathComponent("a.txt")).id
        let second = try FileEntry(url: tab.directory.appendingPathComponent("b.txt")).id
        tab.selection = [first]
        try await wait("the first file selected") { fileTable(panel, in: host)?.selectedRow == 1 }
        try pressDownArrow(in: host)
        try await wait("Down to select the second file") { tab.selection == [second] }
    }

    func testNewTabFocus() async throws {
        let host = try await hostMainWindow()
        try await checkTabFocus(in: host) { host.model.createTab(in: .left) }
    }

    private func hostWithTwoTabs(in panel: PanelID = .left) async throws -> Host {
        let host = try await hostMainWindow()
        let old = try XCTUnwrap(fileTable(panel, in: host))
        host.model.createTab(in: panel)
        try await wait("second tab") { fileTable(panel, in: host).map { $0 !== old && $0.numberOfRows == 3 } == true }
        return host
    }

    func testNextTabFocus() async throws {
        let host = try await hostWithTwoTabs()
        try await checkTabFocus(in: host) { host.model.cycleTab(in: .left, by: 1) }
    }

    func testPreviousTabFocusOnRight() async throws {
        let host = try await hostWithTwoTabs(in: .right)
        try await checkTabFocus(in: host, panel: .right) { host.model.cycleTab(in: .right, by: -1) }
    }

    func testClosingActiveTabFocus() async throws {
        let host = try await hostWithTwoTabs()
        try await checkTabFocus(in: host) { XCTAssertTrue(host.model.closeTab(host.model.active, in: .left)) }
    }

    func testSelectingTabFocus() async throws {
        let host = try await hostWithTwoTabs()
        try await checkTabFocus(in: host) { host.model.activateTab(host.model.leftTabs[0], in: .left) }
    }

    func testReturningFromIconsFocus() async throws {
        let host = try await hostMainWindow()
        host.model.leftPanel.setViewMode(.icons)
        try await wait("icons") { host.window.firstResponder is FileIconGridView.CollectionView }
        try await checkTabFocus(in: host) { host.model.leftPanel.setViewMode(.list) }
    }

    private func editPath(in host: Host) async throws {
        host.model.leftPanel.requestPathEditing()
        try await wait("path editor") { fieldEditor(in: host)?.delegate is FocusablePathNSTextField }
    }

    func testNewTabFocusWhileEditingOldPath() async throws {
        let host = try await hostMainWindow()
        try await editPath(in: host)
        try await checkTabFocus(in: host) { host.model.createTab(in: .left) }
    }

    func testStartupLeavesKeysWithWindow() async throws {
        let host = try await hostMainWindow(activate: false)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(host.window.firstResponder === host.window)
    }

    private func checkBackgroundClose(in host: Host) async throws {
        let responder = try XCTUnwrap(host.window.firstResponder)
        XCTAssertTrue(host.model.closeTab(host.model.leftTabs[0], in: .left))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(host.window.firstResponder === responder)
    }

    func testBackgroundClosePreservesPath() async throws {
        let host = try await hostWithTwoTabs()
        try await editPath(in: host)
        try await checkBackgroundClose(in: host)
    }

    func testBackgroundClosePreservesFilter() async throws {
        let host = try await hostWithTwoTabs()
        host.model.active.openQuickSearch()
        try await wait("filter") { fieldEditor(in: host) != nil }
        try await checkBackgroundClose(in: host)
    }

    func testBackgroundClosePreservesTerminal() async throws {
        let host = try await hostWithTwoTabs()
        _ = try focusTerminal(in: host)
        try await checkBackgroundClose(in: host)
    }

    private func returnToLockedTab() async throws -> Host {
        let host = try await openPasswordPrompt()
        let locked = host.model.leftPanel
        host.model.createTab(in: .left)
        try await wait("folder tab") { fileTable(.left, in: host) != nil }
        host.model.activateTab(locked, in: .left)
        try await wait("password prompt again") { fileTable(.left, in: host) == nil && fieldEditor(in: host) != nil }
        return host
    }

    func testUnlockAfterTabSwitchPreservesPath() async throws {
        let host = try await returnToLockedTab()
        try await editPath(in: host)
        try await unlockArchive(in: host)
        XCTAssertTrue(fieldEditor(in: host)?.delegate is FocusablePathNSTextField)
    }

    func testUnlockAfterTabSwitchPreservesTerminal() async throws {
        let host = try await returnToLockedTab()
        let terminal = try focusTerminal(in: host)
        try await unlockArchive(in: host)
        XCTAssertTrue(host.window.firstResponder === terminal)
    }

    func testAttachedSheetBlocksListFocus() async throws {
        final class SheetHost: NSWindow {
            var simulatedSheet: NSWindow?
            override var attachedSheet: NSWindow? { simulatedSheet }
        }
        let window = SheetHost(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let list = NSTableView()
        window.contentView = list
        window.simulatedSheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        TableFocusRequest(yieldsToOtherInput: false).scheduleFocus(on: list, firstListUpdate: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(window.firstResponder === window)
    }

    /// Chosen from the menu, a tab switch asks for the focus before its new list is in the window.
    private func checkFocusRequestedBeforeWindow(_ list: NSView) async throws {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        TableFocusRequest(yieldsToOtherInput: false).scheduleFocus(on: list, firstListUpdate: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        window.contentView?.addSubview(list)
        try await wait("the list to take the keys once it is in the window") { window.firstResponder === list }

        // The request is used up: moving the list again must not take the keys back.
        window.makeFirstResponder(nil)
        list.removeFromSuperview()
        window.contentView?.addSubview(list)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(window.firstResponder === window)
    }

    /// A table without a column or rows refuses the keys.
    private func listWithOneRow() -> (FileTableView.ContextFileTableView, NSTableViewDataSource) {
        final class OneRow: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 1 }
        }
        let list = FileTableView.ContextFileTableView()
        let rows = OneRow()
        list.addTableColumn(NSTableColumn(identifier: .init("name")))
        list.dataSource = rows
        list.reloadData()
        XCTAssertTrue(list.acceptsFirstResponder)
        return (list, rows)
    }

    func testListTakesFocusRequestedBeforeItsWindow() async throws {
        let (list, rows) = listWithOneRow()
        try await checkFocusRequestedBeforeWindow(list)
        withExtendedLifetime(rows) {}
    }

    func testIconGridTakesFocusRequestedBeforeItsWindow() async throws {
        try await checkFocusRequestedBeforeWindow(FileIconGridView.CollectionView())
    }

    func testFocusRequestedBeforeItsWindowYieldsToATextField() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(field)
        let (list, rows) = listWithOneRow()
        TableFocusRequest(yieldsToOtherInput: false).scheduleFocus(on: list)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(window.makeFirstResponder(field))
        window.contentView?.addSubview(list)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(field.currentEditor())
        withExtendedLifetime(rows) {}
    }

    func testEscapeInThePathFieldGivesTheKeysBackToThatPanelsList() async throws {
        let host = try await hostMainWindow()
        let panel = host.model.leftPanel
        panel.requestPathEditing()
        try await wait("the path field to have the keys") {
            (fieldEditor(in: host)?.delegate as? FocusablePathNSTextField) != nil
        }

        try pressEscape(in: host)
        try await wait("the left list to have the keys after Escape") { listHasKeys(.left, in: host) }
        XCTAssertFalse(host.window.firstResponder is NSTextView)

        // The first arrow key moves the selection in that list.
        try pressDownArrow(in: host)
        let second = try FileEntry(url: host.files[1]).id
        try await wait("the arrow key to move the selection") { panel.selection == [second] }
    }

    /// When the path field closes because the other panel became active, only that panel asks
    /// for the keys.
    func testPathFieldClosedByTheOtherPanelDoesNotTakeTheKeysBack() async throws {
        let host = try await hostMainWindow()
        let panel = host.model.leftPanel
        panel.requestPathEditing()
        try await wait("the path field to have the keys") {
            (fieldEditor(in: host)?.delegate as? FocusablePathNSTextField) != nil
        }
        let leftRequest = panel.tableFocusRequest

        host.model.activate(.right)
        try await wait("the right list to have the keys") { listHasKeys(.right, in: host) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(panel.tableFocusRequest, leftRequest, "The left panel must not ask for the keys")
        XCTAssertTrue(listHasKeys(.right, in: host))
    }

    func testEscapeThatClosesTheFilterGivesTheKeysBackToTheList() async throws {
        let host = try await hostMainWindow()
        let panel = host.model.leftPanel
        panel.openQuickSearch()
        try await wait("the filter to have the keys") { fieldEditor(in: host) != nil }
        panel.quickSearchQuery = "zzz"
        let request = panel.tableFocusRequest

        // The first Escape only clears the text; the filter keeps the keys.
        try pressEscape(in: host)
        XCTAssertEqual(panel.quickSearchQuery, "")
        XCTAssertTrue(panel.isQuickSearchPresented)
        XCTAssertEqual(panel.tableFocusRequest, request)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(fieldEditor(in: host))

        // The second Escape closes it and the list has the keys again.
        try pressEscape(in: host)
        XCTAssertFalse(panel.isQuickSearchPresented)
        try await wait("the left list to have the keys after the filter closed") { listHasKeys(.left, in: host) }
        try pressDownArrow(in: host)
        let second = try FileEntry(url: host.files[1]).id
        try await wait("the arrow key to move the selection") { panel.selection == [second] }
    }

    /// Enters `sample.zip` (one.txt, two.txt) from the left folder with Return.
    private func enterSampleArchive() async throws -> Host {
        let host = try await hostMainWindow { folder in
            let archive = try Archive(url: folder.appendingPathComponent("sample.zip"), accessMode: .create)
            for name in ["one.txt", "two.txt"] {
                let data = Data(name.utf8)
                try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                                     bufferSize: 64) { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<min(start + size, data.count))
                }
            }
        }
        let panel = host.model.leftPanel
        let directoryList = try XCTUnwrap(fileTable(.left, in: host))
        panel.selection = [try FileEntry(url: host.left.appendingPathComponent("sample.zip")).id]

        host.model.openSelection()
        try await wait("the archive listing") {
            guard let browser = panel.archiveBrowser, !browser.isLoading, browser.items.count == 2,
                  let list = fileTable(.left, in: host) else { return false }
            return list !== directoryList && list.numberOfRows == 3
        }
        return host
    }

    private func openPasswordPrompt() async throws -> Host {
        let host = try await hostMainWindow { folder in
            _ = try ArchivePasswordTests.fixture(ArchivePasswordTests.zipCrypto, in: folder)
        }
        let panel = host.model.leftPanel
        panel.selection = [try FileEntry(url: host.left.appendingPathComponent(ArchivePasswordTests.zipCrypto)).id]
        host.model.openSelection()
        try await wait("the archive password prompt") {
            panel.archiveBrowser?.passwordRequest == .required && fileTable(.left, in: host) == nil
        }
        return host
    }

    private func unlockArchive(in host: Host) async throws {
        let browser = try XCTUnwrap(host.model.leftPanel.archiveBrowser)
        browser.submitPassword(ArchivePasswordTests.zipCryptoPassword)
        try await wait("the unlocked archive listing") {
            !browser.isLoading && !browser.items.isEmpty && fileTable(.left, in: host) != nil
        }
        // Allow the listing's deferred focus request to run.
        try await Task.sleep(nanoseconds: 150_000_000)
    }

    private func focusTerminal(in host: Host) throws -> SwiftTerm.TerminalView {
        let terminal = SwiftTerm.TerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 200))
        try XCTUnwrap(host.window.contentView).addSubview(terminal)
        XCTAssertTrue(host.window.makeFirstResponder(terminal))
        XCTAssertTrue(host.window.firstResponder === terminal)
        return terminal
    }

    func testDelayedArchiveListingPreservesPathEditing() async throws {
        let host = try await openPasswordPrompt()
        host.model.leftPanel.requestPathEditing()
        try await wait("the path field to have the keys") {
            fieldEditor(in: host)?.delegate is FocusablePathNSTextField
        }
        try await unlockArchive(in: host)
        XCTAssertTrue(fieldEditor(in: host)?.delegate is FocusablePathNSTextField)
        XCTAssertFalse(listHasKeys(.left, in: host))
    }

    func testDelayedArchiveListingPreservesTerminalFocus() async throws {
        let host = try await openPasswordPrompt()
        let terminal = try focusTerminal(in: host)
        try await unlockArchive(in: host)
        XCTAssertTrue(host.window.firstResponder === terminal)
        XCTAssertFalse(listHasKeys(.left, in: host))
    }

    func testArchiveListingTakesFocusFromDismissedPasswordPrompt() async throws {
        let host = try await openPasswordPrompt()
        try await wait("the password field to have the keys") { fieldEditor(in: host) != nil }
        try await unlockArchive(in: host)
        XCTAssertTrue(listHasKeys(.left, in: host))
    }

    func testLeavingAnArchivePreservesTerminalFocus() async throws {
        let host = try await enterSampleArchive()
        try await wait("the archive list to have the keys") { listHasKeys(.left, in: host) }
        let archiveList = try XCTUnwrap(fileTable(.left, in: host))
        let terminal = try focusTerminal(in: host)
        host.model.goParent()
        try await wait("the folder listing") {
            host.model.leftPanel.archiveBrowser == nil && fileTable(.left, in: host).map { $0 !== archiveList } == true
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(host.window.firstResponder === terminal)
        XCTAssertFalse(listHasKeys(.left, in: host))
    }

    func testReturningToIconsDoesNotReplayAnExplicitArchiveFocusRequest() async throws {
        let host = try await enterSampleArchive()
        let panel = host.model.leftPanel
        try await wait("the archive list to have the keys") { listHasKeys(.left, in: host) }
        panel.setViewMode(.icons)
        try await Task.sleep(nanoseconds: 150_000_000)
        let terminal = try focusTerminal(in: host)
        host.model.goParent()
        try await wait("the folder icon grid") {
            panel.usesIconGrid && fileTable(.left, in: host) == nil
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(host.window.firstResponder === terminal)
    }

    func testDeferredPassiveFocusStaysWithTheNewlyActivePanel() async throws {
        let host = try await hostMainWindow()
        let leftList = try XCTUnwrap(fileTable(.left, in: host))
        let rightList = try XCTUnwrap(fileTable(.right, in: host))
        let panel = host.model.leftPanel
        panel.requestTableFocus(yieldingToOtherInput: true)
        panel.tableFocusRequest.scheduleFocus(on: leftList)

        host.model.activate(.right, requestFocus: false)
        XCTAssertTrue(host.window.makeFirstResponder(rightList))
        XCTAssertTrue(listHasKeys(.right, in: host))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(listHasKeys(.right, in: host), "The newly active right list lost the keys")
        XCTAssertFalse(listHasKeys(.left, in: host), "The inactive left list took the keys")
    }

    func testDeferredFocusChecksInputWhenItRunsAndExplicitActivationStillWorks() async throws {
        let host = try await hostMainWindow()
        let list = try XCTUnwrap(fileTable(.left, in: host))
        TableFocusRequest(yieldsToOtherInput: true).scheduleFocus(on: list)
        let terminal = try focusTerminal(in: host)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(host.window.firstResponder === terminal)
        host.model.activate(.left)
        try await wait("explicit activation to focus the list") { listHasKeys(.left, in: host) }
    }

    func testEnteringAnArchiveLeavesTheKeysWithItsList() async throws {
        let host = try await enterSampleArchive()
        let panel = host.model.leftPanel
        try await wait("the archive list to have the keys") { listHasKeys(.left, in: host) }

        // Nothing is selected in a newly entered archive: the first arrow key selects "..",
        // the next one the first member.
        XCTAssertTrue(panel.archiveSelection.isEmpty)
        XCTAssertFalse(panel.parentRowSelected)
        try pressDownArrow(in: host)
        try await wait("the arrow key to select the parent row") { panel.parentRowSelected }
        try pressDownArrow(in: host)
        let first = try XCTUnwrap(panel.archiveBrowser?.items.first { $0.name == "one.txt" }).path
        try await wait("the arrow key to select the first member") { panel.archiveSelection == [first] }
    }

    func testLeavingAnArchiveGivesTheKeysToTheFoldersList() async throws {
        let host = try await enterSampleArchive()
        let panel = host.model.leftPanel
        try await wait("the archive list to have the keys") { listHasKeys(.left, in: host) }
        let archiveList = try XCTUnwrap(fileTable(.left, in: host))

        // Backspace at the archive's root.
        host.model.goParent()
        let archiveID = try FileEntry(url: host.left.appendingPathComponent("sample.zip")).id
        try await wait("the folder listing with the archive selected") {
            panel.archiveBrowser == nil && !panel.isLoading && panel.selection == [archiveID]
                && fileTable(.left, in: host).map { $0 !== archiveList && $0.numberOfRows == 4 } == true
        }
        try await wait("the folder list to have the keys") { listHasKeys(.left, in: host) }

        // The archive is the last row (.., a.txt, b.txt, sample.zip); the arrow key moves up.
        try pressArrow(keyCode: 126, function: NSUpArrowFunctionKey, in: host)
        let second = try FileEntry(url: host.files[1]).id
        try await wait("the arrow key to move the selection") { panel.selection == [second] }
    }
}
