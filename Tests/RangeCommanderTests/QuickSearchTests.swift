import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import RangeCommander

@MainActor
final class QuickSearchTests: XCTestCase {
    func testMatcherSupportsSubstringGlobEscapesAndCanonicalUnicode() {
        XCTAssertTrue(QuickSearch.matches(query: "rEpOrT", name: "Annual-report.TXT"))
        XCTAssertTrue(QuickSearch.matches(query: "*.torrent", name: "movie.TORRENT"))
        XCTAssertTrue(QuickSearch.matches(query: "film*2024*", name: "Film title 2024.mkv"))
        XCTAssertTrue(QuickSearch.matches(query: #"literal\*star"#, name: "a literal*star.txt"))
        XCTAssertTrue(QuickSearch.matches(query: #"a\\b"#, name: #"A\B.txt"#))
        XCTAssertTrue(QuickSearch.matches(query: #"a\q"#, name: #"a\q.txt"#))
        XCTAssertTrue(QuickSearch.matches(query: "cafe\u{301}", name: "café.txt"))
        XCTAssertFalse(QuickSearch.matches(query: "*.torrent", name: "movie.mp4"))
    }

    func testCaseSensitiveMatcherSkipsOnlyCaseFolding() {
        XCTAssertTrue(QuickSearch.matches(query: "*.pdf", name: "a.pdf", caseSensitive: true))
        XCTAssertFalse(QuickSearch.matches(query: "*.PDF", name: "a.pdf", caseSensitive: true))
        XCTAssertFalse(QuickSearch.matches(query: "Report", name: "annual-report.txt", caseSensitive: true))
        XCTAssertTrue(QuickSearch.matches(query: "cafe\u{301}*", name: "café.txt", caseSensitive: true))
        XCTAssertFalse(QuickSearch.matches(query: "CAFÉ*", name: "café.txt", caseSensitive: true))
        XCTAssertTrue(QuickSearch.matches(query: "CAFÉ*", name: "café.txt"))
    }

    /// #214: a query with an unescaped `*` is a mask for the whole name; without one it
    /// stays a substring search.
    func testMaskWithWildcardMatchesWholeNameAndPlainQueryStaysSubstring() {
        func match(_ query: String, _ name: String, caseSensitive: Bool = false) -> Bool {
            QuickSearch.matches(query: query, name: name, caseSensitive: caseSensitive)
        }
        XCTAssertTrue(match("*.pdf", "a.pdf"))
        XCTAssertFalse(match("*.pdf", "a.pdf.txt"), "A mask must match the whole name")
        XCTAssertTrue(match("a*", "apple"))
        XCTAssertFalse(match("a*", "banana"), "A mask is anchored at the start")
        XCTAssertFalse(match("film*2024", "Film title 2024.mkv"))
        XCTAssertTrue(match("*report*", "annual report.txt"))
        XCTAssertTrue(match("*REPORT*", "report"))

        XCTAssertTrue(match("rep", "annual report.txt"), "Without * the query is a substring")
        XCTAssertTrue(match(#"literal\*star"#, "a literal*star.txt"), "An escaped * keeps substring matching")
        XCTAssertTrue(match(#"\*"#, "a*b.txt"))
        XCTAssertFalse(match(#"\*"#, "ab.txt"))

        XCTAssertTrue(match("*", "anything.txt"))
        XCTAssertTrue(match("*", ""))
        XCTAssertTrue(match("**", "anything.txt"))
        XCTAssertTrue(match("a**", "apple"))
        XCTAssertFalse(match("a**", "banana"))
        XCTAssertTrue(match("a*b*c", "abc"))
        XCTAssertTrue(match("a*b*c", "aXbYc"))
        XCTAssertFalse(match("a*b*c", "abcd"))
        XCTAssertFalse(match("a*b*c", "xabc"))
        XCTAssertTrue(match("*a*b*", "xaybz"))

        XCTAssertTrue(match(#"*\*"#, "a*"), "An escaped * is a literal at the end of the name")
        XCTAssertFalse(match(#"*\*"#, "a*b"))
        XCTAssertTrue(match(#"*\\b"#, #"A\b"#))
        XCTAssertFalse(match(#"*\\b"#, #"a\b.txt"#))
        XCTAssertTrue(match("what?*", "what?.txt"), "? is literal")
        XCTAssertFalse(match("what?*", "what1.txt"))
        XCTAssertFalse(match("*?", "x?y"))

        XCTAssertTrue(match("*.PDF", "a.PDF", caseSensitive: true))
        XCTAssertFalse(match("*.PDF", "a.pdf", caseSensitive: true))
        XCTAssertFalse(match("A*", "apple", caseSensitive: true))
        XCTAssertTrue(match("A*", "apple"))
        XCTAssertTrue(match("*cafe\u{301}", "café", caseSensitive: true), "Canonical precomposition still applies")
        XCTAssertFalse(match("*cafe\u{301}", "café.txt", caseSensitive: true))
    }

    func testKeyboardRoutingPrioritizesListNavigationOverPrivateUseCharacters() {
        XCTAssertEqual(route(keyCode: 125, characters: "\u{F701}", filterActive: true, listFocused: true), .next)
        XCTAssertEqual(route(keyCode: 126, characters: "\u{F700}", filterActive: true, listFocused: true), .previous)
        XCTAssertEqual(route(keyCode: 36, characters: "\r", filterActive: true, listFocused: true), .activate)
        XCTAssertEqual(route(keyCode: 0, characters: "n", filterActive: true, listFocused: true), .insert("n"))
        XCTAssertEqual(route(keyCode: 53, characters: "\u{1B}", filterActive: true, listFocused: true), .cancel)
    }

    func testKeyboardRoutingFindsSwiftUIListThroughResponderChain() {
        let table = NSTableView()
        let hostingView = NSView()
        hostingView.nextResponder = table

        XCTAssertTrue(LiveFilterKeyRouting.listHasFocus(firstResponder: hostingView))
        XCTAssertEqual(
            route(
                keyCode: 45,
                characters: "n",
                filterActive: false,
                listFocused: LiveFilterKeyRouting.listHasFocus(firstResponder: hostingView)
            ),
            .insert("n")
        )

        let archiveSheetWindow = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        XCTAssertTrue(LiveFilterKeyRouting.archiveListHasFocus(firstResponder: archiveSheetWindow, window: archiveSheetWindow))
        XCTAssertEqual(
            route(
                keyCode: 45,
                characters: "n",
                filterActive: false,
                listFocused: LiveFilterKeyRouting.archiveListHasFocus(firstResponder: archiveSheetWindow, window: archiveSheetWindow)
            ),
            .insert("n")
        )
        XCTAssertFalse(LiveFilterKeyRouting.listHasFocus(firstResponder: NSView()))

        let swiftUIList = AccessibleListResponderView()
        XCTAssertTrue(LiveFilterKeyRouting.listHasFocus(firstResponder: swiftUIList))
        XCTAssertEqual(
            route(
                keyCode: 45,
                characters: "n",
                filterActive: false,
                listFocused: LiveFilterKeyRouting.listHasFocus(firstResponder: swiftUIList)
            ),
            .insert("n")
        )
    }

    func testKeyboardRoutingPreservesTextInputAndGlobalShortcutBehavior() {
        XCTAssertNil(route(keyCode: 125, characters: "\u{F701}", filterActive: true, listFocused: true, textInputFocused: true))
        XCTAssertNil(route(keyCode: 0, characters: "n", filterActive: false, listFocused: false))
        XCTAssertNil(route(keyCode: 125, characters: "\u{F701}", filterActive: false, listFocused: true))
        XCTAssertEqual(
            LiveFilterKeyRouting.action(
                keyCode: 3,
                modifiers: [.command, .shift],
                characters: "f",
                charactersIgnoringModifiers: "f",
                filterActive: false,
                listFocused: false,
                textInputFocused: false
            ),
            .open
        )
        XCTAssertNil(
            LiveFilterKeyRouting.action(
                keyCode: 3,
                modifiers: [.command, .shift],
                characters: "f",
                charactersIgnoringModifiers: "f",
                filterActive: false,
                listFocused: false,
                textInputFocused: true
            )
        )
    }

    func testGlobalFilterRoutingLeavesSpaceToTheActualResponder() {
        XCTAssertNil(route(keyCode: 49, characters: " ", filterActive: false, listFocused: true))
        XCTAssertNil(route(keyCode: 0, characters: " ", filterActive: false, listFocused: true))
        XCTAssertNil(route(keyCode: 0, characters: " ", filterActive: true, listFocused: true))
        XCTAssertNil(route(keyCode: 0, characters: " ", filterActive: true, listFocused: true, textInputFocused: true))
        XCTAssertNil(route(keyCode: 49, characters: " ", filterActive: true, listFocused: true))
        XCTAssertNil(route(keyCode: 49, characters: " ", filterActive: true, listFocused: true, textInputFocused: true))
        XCTAssertNil(route(keyCode: 49, characters: " ", filterActive: false, listFocused: false))
    }

    func testSpaceIsDispatchedOnlyToNativeTableAndCannotAlsoOpenTheGlobalFilter() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 0
        ))
        let table = FileTableView.ContextFileTableView()
        var selected = true
        var toggles = 0
        table.onSpace = { selected.toggle(); toggles += 1 }
        // Exercise the actual native keyDown handler and global bridge policy with one event.
        table.keyDown(with: event)
        XCTAssertFalse(selected)
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(LiveFilterKeyRouting.defersSpaceToResponder(keyCode: event.keyCode, characters: event.characters))
        for listFocused in [true, false] {
            XCTAssertNil(LiveFilterKeyRouting.action(
                keyCode: event.keyCode, modifiers: event.modifierFlags,
                characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                filterActive: false, listFocused: listFocused, textInputFocused: false
            ), "Global filtering must ignore Space even when focus detection is unreliable")
        }
        XCTAssertNil(route(keyCode: event.keyCode, characters: " ", filterActive: true,
                           listFocused: false, textInputFocused: true), "Text input retains the event")
    }

    func testPreviewNavigationDoesNotCommitAnOperationTarget() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PreviewSelection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["match-one.txt", "match-two.txt", "hidden.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let panel = PanelModel(directory: directory)
        try await waitForPanel(panel)
        let first = try XCTUnwrap(panel.entries.first { $0.name == "match-one.txt" })
        let second = try XCTUnwrap(panel.entries.first { $0.name == "match-two.txt" })
        let hidden = try XCTUnwrap(panel.entries.first { $0.name == "hidden.txt" })
        panel.selection = [hidden.id]
        panel.quickSearchQuery = "match"
        XCTAssertEqual(panel.quickSearchPreviewID, first.id)
        panel.moveQuickSearchPreview(by: 1)
        XCTAssertEqual(panel.quickSearchPreviewID, second.id)
        XCTAssertEqual(panel.selection, [hidden.id])
        XCTAssertTrue(panel.selectedURLs.isEmpty)
        panel.confirmQuickSearch()
        XCTAssertEqual(panel.selection, [hidden.id])
    }

    private func route(
        keyCode: UInt16,
        characters: String,
        filterActive: Bool,
        listFocused: Bool,
        textInputFocused: Bool = false
    ) -> LiveFilterKeyAction? {
        LiveFilterKeyRouting.action(
            keyCode: keyCode,
            modifiers: [],
            characters: characters,
            charactersIgnoringModifiers: characters,
            filterActive: filterActive,
            listFocused: listFocused,
            textInputFocused: textInputFocused
        )
    }

    func testLiveFilterPreservesCommittedSelectionButTargetsOnlyVisibleItems() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LiveFilterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("keep.txt"))
        try Data().write(to: directory.appendingPathComponent("hide.txt"))

        let panel = PanelModel(directory: directory)
        try await waitForPanel(panel)
        let visible = try XCTUnwrap(panel.entries.first { $0.name == "keep.txt" })
        let hidden = try XCTUnwrap(panel.entries.first { $0.name == "hide.txt" })
        panel.selection = [hidden.id]
        panel.openQuickSearch()
        panel.quickSearchQuery = "k"
        XCTAssertEqual(panel.visibleEntries.map(\.id), [visible.id])
        XCTAssertEqual(panel.selection, [hidden.id])
        XCTAssertTrue(panel.selectedURLs.isEmpty)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 1)
        panel.selection = [visible.id, hidden.id]
        XCTAssertEqual(panel.selectedEntries.map(\.id), [visible.id])
        panel.quickSearchQuery = "keep*"
        XCTAssertEqual(panel.selection, [visible.id, hidden.id])
        panel.moveQuickSearchPreview(by: 1)
        XCTAssertEqual(panel.selection, [visible.id, hidden.id])
        panel.quickSearchQuery = "does-not-match"
        XCTAssertTrue(panel.visibleEntries.isEmpty)
        XCTAssertTrue(panel.selectedEntries.isEmpty)
        XCTAssertEqual(panel.selection, [visible.id, hidden.id])
        XCTAssertEqual(panel.visibleSelectedItemCount, 0)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 2)
        panel.quickSearchQuery = ""
        XCTAssertEqual(Set(panel.selectedURLs), Set([visible.url, hidden.url]))
        panel.quickSearchQuery = String(repeating: "a", count: 300)
        XCTAssertEqual(panel.quickSearchQuery.unicodeScalars.count, 256)
    }

    func testCancelledAndFailedNavigationPreserveCommittedSelectionHiddenByLiveFilter() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("QuickSearchRollback-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("needle.md"))

        let panel = PanelModel(directory: root)
        try await waitForPanel(panel)
        let needleID = try XCTUnwrap(panel.entries.first { $0.name == "needle.md" }?.id)

        // A failed navigation restores its fallback after the query changed while
        // the destination's entries were being loaded.
        panel.openQuickSearch()
        panel.quickSearchQuery = "needle"
        panel.selection = [needleID]
        panel.navigate(to: root.appendingPathComponent("missing", isDirectory: true))
        panel.quickSearchQuery = "does-not-match"
        try await waitForPanel(panel)
        XCTAssertEqual(panel.quickSearchQuery, "does-not-match")
        XCTAssertTrue(panel.isQuickSearchPresented)
        XCTAssertEqual(panel.selection, [needleID])
        XCTAssertTrue(panel.selectedEntries.isEmpty)
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.selectedEntries.map(\.id), [needleID])

        // Cancellation uses a separate fallback restoration path; hidden IDs
        // remain committed and become actionable again when the filter clears.
        panel.quickSearchQuery = "needle"
        panel.selection = [needleID]
        panel.navigate(to: destination)
        panel.quickSearchQuery = "does-not-match"
        panel.cancelLoading()
        XCTAssertEqual(panel.quickSearchQuery, "does-not-match")
        XCTAssertTrue(panel.isQuickSearchPresented)
        XCTAssertEqual(panel.selection, [needleID])
        XCTAssertTrue(panel.selectedEntries.isEmpty)
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.selectedEntries.map(\.id), [needleID])
    }

    func testEscapeClearsThenClosesFilterAndReopeningKeepsCurrentQuery() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LiveFilterEscape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let panel = PanelModel(directory: directory)
        try await waitForPanel(panel)

        panel.openQuickSearch()
        panel.quickSearchQuery = "first"
        panel.openQuickSearch()
        XCTAssertEqual(panel.quickSearchQuery, "first")
        panel.cancelQuickSearch()
        XCTAssertTrue(panel.isQuickSearchPresented)
        XCTAssertEqual(panel.quickSearchQuery, "")
        panel.cancelQuickSearch()
        XCTAssertFalse(panel.isQuickSearchPresented)
    }

    func testSuccessfulNavigationClosesOnlyTheNavigatedPanelsQuickSearch() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("QuickSearchNavigation-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let otherDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("QuickSearchOther-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherDirectory)
        }
        try Data().write(to: root.appendingPathComponent("report.txt"))
        try Data().write(to: otherDirectory.appendingPathComponent("keep.txt"))

        let panel = PanelModel(directory: root)
        let otherPanel = PanelModel(directory: otherDirectory)
        try await waitForPanel(panel)
        try await waitForPanel(otherPanel)
        let otherEntryID = try XCTUnwrap(otherPanel.entries.first?.id)
        otherPanel.selection = [otherEntryID]
        panel.openQuickSearch()
        panel.quickSearchQuery = "report"
        otherPanel.openQuickSearch()
        otherPanel.quickSearchQuery = "keep"

        panel.navigate(to: destination)
        try await waitForPanel(panel)

        XCTAssertFalse(panel.isQuickSearchPresented)
        XCTAssertEqual(panel.quickSearchQuery, "")
        XCTAssertTrue(otherPanel.isQuickSearchPresented)
        XCTAssertEqual(otherPanel.quickSearchQuery, "keep")
        XCTAssertEqual(otherPanel.selection, [otherEntryID])
    }

    func testMaskReplacesOnlyVisibleBasenameMatchesAndClearsHiddenSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MaskSelection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["Report.TXT", "hidden.md", "literal*star.txt", "literal?name.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder.txt"), withIntermediateDirectories: false)
        let panel = PanelModel(directory: directory)
        let otherPanel = PanelModel(directory: directory)
        try await waitForPanel(panel)
        try await waitForPanel(otherPanel)
        let report = try XCTUnwrap(panel.entries.first { $0.name == "Report.TXT" })
        let hidden = try XCTUnwrap(panel.entries.first { $0.name == "hidden.md" })
        let folder = try XCTUnwrap(panel.entries.first { $0.name == "folder.txt" })
        otherPanel.selection = [hidden.id]
        panel.selection = [hidden.id]
        panel.quickSearchQuery = ".txt"

        for mask in ["*.txt", "does-not-match", #"literal\*star"#, "literal?name"] {
            let count = panel.maskMatchCount(mask)
            XCTAssertTrue(panel.replaceSelection(matching: mask))
            XCTAssertEqual(count, panel.selectedEntries.count, "Preview must match selection for \(mask)")
        }

        XCTAssertTrue(panel.replaceSelection(matching: "report*"))
        XCTAssertEqual(panel.selection, [report.id], "Case-insensitive basename match replaces hidden selection")
        XCTAssertEqual(panel.visibleSelectedItemCount, 1)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 0)
        XCTAssertEqual(otherPanel.selection, [hidden.id], "Selection is scoped to its owning panel")
        XCTAssertTrue(panel.replaceSelection(matching: "*"))
        XCTAssertEqual(panel.selection, Set(panel.visibleEntries.map(\.id)))
        XCTAssertTrue(panel.selection.contains(folder.id), "Visible folders are selectable")
        XCTAssertFalse(panel.selection.contains(hidden.id))
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertTrue(panel.replaceSelection(matching: #"literal\*star"#))
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["literal*star.txt"])
        XCTAssertTrue(panel.replaceSelection(matching: "literal?name"))
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["literal?name.txt"], "Question mark is literal, as in the filename filter")
        XCTAssertFalse(panel.replaceSelection(matching: ""))
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["literal?name.txt"], "Empty mask cannot silently change selection")
        XCTAssertTrue(panel.replaceSelection(matching: "does-not-match"))
        XCTAssertTrue(panel.selection.isEmpty)
        XCTAssertTrue(panel.selectedURLs.isEmpty)
        panel.quickSearchQuery = ""
        XCTAssertTrue(panel.selection.isEmpty, "Replacing selection must not resurrect hidden selections")
    }

    /// #214: the panel's live filter and its selection summary treat a `*` query as a whole-name mask.
    func testLiveFilterMaskMatchesWholeNames() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MaskFilter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["a.pdf", "a.pdf.txt", "apple.txt", "banana.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let panel = PanelModel(directory: directory)
        try await waitForPanel(panel)
        panel.selection = Set(panel.entries.map(\.id))

        panel.quickSearchQuery = "*.pdf"
        XCTAssertEqual(panel.visibleEntries.map(\.name), ["a.pdf"])
        XCTAssertEqual(panel.selectionSummary.visibleCount, 1)
        panel.quickSearchQuery = "a*"
        XCTAssertEqual(Set(panel.visibleEntries.map(\.name)), ["a.pdf", "a.pdf.txt", "apple.txt"])
        panel.quickSearchQuery = "pdf"
        XCTAssertEqual(Set(panel.visibleEntries.map(\.name)), ["a.pdf", "a.pdf.txt"], "Without * the filter stays a substring")
    }

    /// #214: Select by Mask matches the whole name when the mask has a `*`.
    func testSelectByMaskMatchesWholeNames() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MaskWhole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["a.pdf", "a.pdf.txt", "banana.pdf"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let panel = PanelModel(directory: directory)
        try await waitForPanel(panel)

        XCTAssertEqual(panel.maskMatchCount("*.pdf"), 2)
        XCTAssertTrue(panel.replaceSelection(matching: "*.pdf"))
        XCTAssertEqual(Set(panel.selectedEntries.map(\.name)), ["a.pdf", "banana.pdf"])
        XCTAssertTrue(panel.replaceSelection(matching: "a*"))
        XCTAssertEqual(Set(panel.selectedEntries.map(\.name)), ["a.pdf", "a.pdf.txt"])
        XCTAssertTrue(panel.replaceSelection(matching: ".pdf"))
        XCTAssertEqual(panel.selectedEntries.count, 3, "Without * the mask stays a substring")
    }

    func testMaskRejectsLoadingAndFailedPanelWithoutChangingSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("MaskUnavailable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("keep.txt"))
        let panel = PanelModel(directory: directory)
        XCTAssertTrue(panel.isLoading)
        XCTAssertNotNil(panel.selectionUnavailableReason)
        XCTAssertFalse(panel.replaceSelection(matching: "*"))
        XCTAssertFalse(panel.invertVisibleSelection())
        try await waitForPanel(panel)
        let entry = try XCTUnwrap(panel.entries.first)
        panel.selection = [entry.id]
        panel.navigate(to: directory.appendingPathComponent("missing", isDirectory: true))
        try await waitForPanel(panel)
        XCTAssertNotNil(panel.loadError)
        XCTAssertNotNil(panel.selectionUnavailableReason)
        XCTAssertFalse(panel.replaceSelection(matching: "nothing"))
        XCTAssertFalse(panel.invertVisibleSelection())
        XCTAssertEqual(panel.selection, [entry.id])
    }

    func testInversionTogglesVisibleItemsOnlyAndPreservesHiddenCommittedSelection() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("InvertSelection-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["visible-one.txt", "visible-two.txt", "hidden.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("visible-folder"), withIntermediateDirectories: false)
        let panel = PanelModel(directory: directory)
        let otherPanel = PanelModel(directory: directory)
        try await waitForPanel(panel)
        try await waitForPanel(otherPanel)
        let firstID = try XCTUnwrap(panel.entries.first { $0.name == "visible-one.txt" }?.id)
        let hiddenID = try XCTUnwrap(panel.entries.first { $0.name == "hidden.txt" }?.id)
        let folderID = try XCTUnwrap(panel.entries.first { $0.name == "visible-folder" }?.id)
        panel.selection = [firstID, hiddenID]
        otherPanel.selection = [firstID]
        panel.quickSearchQuery = "visible"
        let visibleIDs = Set(panel.visibleEntries.map(\.id))

        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.selection, visibleIDs.subtracting([firstID]).union([hiddenID]))
        XCTAssertTrue(panel.selection.contains(folderID))
        XCTAssertEqual(Set(panel.selectedURLs.map(\.path)), visibleIDs.subtracting([firstID]))
        XCTAssertEqual(panel.hiddenSelectedItemCount, 1)
        XCTAssertEqual(panel.visibleSelectedItemCount, 2)
        XCTAssertEqual(otherPanel.selection, [firstID])
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.selection, [firstID, hiddenID], "Two inversions restore selection")
        panel.quickSearchQuery = "no-match"
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.selection, [firstID, hiddenID], "Empty visible scope leaves hidden selection untouched")
        XCTAssertTrue(panel.selectedURLs.isEmpty)
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.selection, [firstID, hiddenID])
        panel.setParentRowSelected(true)
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertEqual(panel.selection, Set(panel.entries.map(\.id)), "Inversion includes actual entries, never the synthetic parent")
    }

    /// The first letters typed in the list reach the query before the field has focus. Taking
    /// focus must not select them, or the next letter typed into the field replaces them. Opening
    /// the filter on purpose (⌘⇧F) still selects a kept query, as other macOS search fields do.
    func testFocusHandOverKeepsTextTypedInTheListAndAppendsTheNextLetter() throws {
        let panel = PanelModel(directory: FileManager.default.temporaryDirectory)
        func field() -> QuickSearchField {
            QuickSearchField(text: Binding(get: { panel.quickSearchQuery }, set: { panel.quickSearchQuery = $0 }),
                             placeholder: "", focusRequest: panel.quickSearchFocusRequest,
                             selectsTextOnFocus: panel.quickSearchFocusSelectsText,
                             onPrevious: {}, onNext: {}, onConfirm: {}, onCancel: {})
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: field())
        hosting.frame = window.contentLayoutRect
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let textField = try XCTUnwrap(Self.descendant(of: hosting, as: NSTextField.self))
        func focusedEditor() throws -> NSTextView {
            hosting.rootView = field()
            hosting.layoutSubtreeIfNeeded()
            for _ in 0..<200 where textField.currentEditor() == nil {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return try XCTUnwrap(textField.currentEditor() as? NSTextView, "The field never took focus")
        }

        // The list keeps focus while "a" and "b" are typed there and the field is asked to focus.
        panel.typeIntoQuickSearch("a")
        panel.typeIntoQuickSearch("b")
        XCTAssertEqual(panel.quickSearchFocusRequest, 1)
        let editor = try focusedEditor()
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 0))

        // "c" now goes to the field.
        editor.insertText("c", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(textField.stringValue, "abc")
        XCTAssertEqual(panel.quickSearchQuery, "abc")

        // Focus returns to the list with the filter kept; ⌘⇧F then selects the whole query.
        window.makeFirstResponder(nil)
        panel.hideQuickSearchOverlay()
        panel.openQuickSearch()
        XCTAssertEqual(try focusedEditor().selectedRange, NSRange(location: 0, length: 3))
    }

    private static func descendant<View: NSView>(of view: NSView, as type: View.Type) -> View? {
        if let match = view as? View { return match }
        for child in view.subviews {
            if let match = descendant(of: child, as: type) { return match }
        }
        return nil
    }

    private func makeEntry(_ name: String) -> FileEntry {
        let url = URL(fileURLWithPath: "/tmp/\(name)")
        return FileEntry(remoteURL: url, name: name, isDirectory: false, size: 0, modified: nil)
    }

    private func waitForPanel(_ panel: PanelModel) async throws {
        for _ in 0..<200 {
            if !panel.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Panel did not finish loading")
    }
}

private final class AccessibleListResponderView: NSView {
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
}
