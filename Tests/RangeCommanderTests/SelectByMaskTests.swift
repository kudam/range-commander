@preconcurrency import AppKit
import Foundation
import XCTest
@testable import RangeCommander

/// #204: Select by Mask can replace, add to or remove from the selection. The dialog is
/// answered through `AppModel.runPrompt`, so no real window opens. Fixtures are disposable
/// files in a temporary folder.
extension RangeCommanderTests {
    private func maskModel(_ names: [String]) async throws -> AppModel {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        for name in names { try Data().write(to: root.appendingPathComponent(name)) }
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.activate(.left)
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        return model
    }

    private func maskIDs(_ names: [String], in panel: PanelModel) throws -> Set<String> {
        Set(try names.map { name in try XCTUnwrap(panel.entries.first { $0.name == name }?.id, name) })
    }

    /// Answers the dialog with `mask` and `response`, and returns the alert it was shown.
    private func answerMaskDialog(_ model: AppModel, mask: String,
                                  _ response: NSApplication.ModalResponse) throws -> NSAlert {
        var shown: NSAlert?
        let original = AppModel.runPrompt
        AppModel.runPrompt = { alert in
            shown = alert
            let field = alert.accessoryView?.subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable }
            field?.stringValue = mask
            return response
        }
        defer { AppModel.runPrompt = original }
        model.selectByMask()
        return try XCTUnwrap(shown, "The mask dialog was not shown")
    }

    func testSelectByMaskDialogOffersReplaceAddRemoveAndCancel() async throws {
        let model = try await maskModel(["a.txt", "b.jpg", "c.jpg", "d.txt", "notes.md"])
        let panel = model.leftPanel
        panel.selection = try maskIDs(["a.txt", "notes.md"], in: panel)

        let alert = try answerMaskDialog(model, mask: "*.jpg", .alertSecondButtonReturn)
        XCTAssertEqual(alert.buttons.map(\.title), [
            L10n.string("selectionMask.replace"), L10n.string("selectionMask.add"),
            L10n.string("selectionMask.remove"), L10n.string("dialog.cancel")
        ])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Return keeps meaning Replace")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}", "Escape cancels")
        let labels = alert.accessoryView?.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isEditable }
        XCTAssertEqual(labels?.map(\.stringValue), [L10n.string("selectionMask.count", 5)], "Live count for the initial *")
        XCTAssertEqual(panel.selection, try maskIDs(["a.txt", "notes.md", "b.jpg", "c.jpg"], in: panel),
                       "Add keeps the existing selection")
        XCTAssertNil(model.errorMessage)

        _ = try answerMaskDialog(model, mask: "*.txt", .alertThirdButtonReturn)
        XCTAssertEqual(panel.selection, try maskIDs(["notes.md", "b.jpg", "c.jpg"], in: panel),
                       "Remove deselects only matching items")

        _ = try answerMaskDialog(model, mask: "*.md", NSApplication.ModalResponse(NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1))
        XCTAssertEqual(panel.selection, try maskIDs(["notes.md", "b.jpg", "c.jpg"], in: panel), "Cancel changes nothing")

        _ = try answerMaskDialog(model, mask: "*.txt", .alertFirstButtonReturn)
        XCTAssertEqual(panel.selection, try maskIDs(["a.txt", "d.txt"], in: panel), "Replace is unchanged")

        for response in [NSApplication.ModalResponse.alertFirstButtonReturn, .alertSecondButtonReturn, .alertThirdButtonReturn] {
            _ = try answerMaskDialog(model, mask: "", response)
            XCTAssertEqual(model.errorMessage, L10n.string("selectionMask.empty"))
            XCTAssertEqual(panel.selection, try maskIDs(["a.txt", "d.txt"], in: panel), "An empty mask changes nothing")
            model.errorMessage = nil
        }

        panel.setParentRowSelected(true)
        _ = try answerMaskDialog(model, mask: "*.jpg", .alertSecondButtonReturn)
        XCTAssertFalse(panel.parentRowSelected, "The parent row is never part of a mask selection")
        XCTAssertEqual(panel.selection, try maskIDs(["b.jpg", "c.jpg"], in: panel))
    }

    func testMaskAddAndRemoveChangeOnlyVisibleMatchesAndKeepHiddenSelections() async throws {
        let model = try await maskModel(["keep-a.txt", "keep-b.jpg", "keep-c.jpg", "hidden.txt", "hidden.jpg"])
        let panel = model.leftPanel
        let hidden = try maskIDs(["hidden.txt", "hidden.jpg"], in: panel)
        panel.selection = try maskIDs(["keep-a.txt"], in: panel).union(hidden)
        panel.quickSearchQuery = "keep"

        XCTAssertEqual(panel.maskMatchCount("*.jpg"), 2)
        XCTAssertTrue(panel.applySelectionMask("*.jpg", mode: .add))
        XCTAssertEqual(panel.selection, try maskIDs(["keep-a.txt", "keep-b.jpg", "keep-c.jpg"], in: panel).union(hidden),
                       "Add selects visible matches only and keeps hidden selections")
        XCTAssertEqual(panel.hiddenSelectedItemCount, 2)

        XCTAssertTrue(panel.applySelectionMask("*.txt", mode: .remove))
        XCTAssertEqual(panel.selection, try maskIDs(["keep-b.jpg", "keep-c.jpg"], in: panel).union(hidden),
                       "Remove deselects visible matches only; hidden.txt stays selected")

        XCTAssertFalse(panel.applySelectionMask("", mode: .add))
        XCTAssertFalse(panel.applySelectionMask("", mode: .remove))
        XCTAssertEqual(panel.selection, try maskIDs(["keep-b.jpg", "keep-c.jpg"], in: panel).union(hidden))

        panel.setParentRowSelected(true)
        XCTAssertTrue(panel.applySelectionMask("*", mode: .remove))
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertTrue(panel.selection.isEmpty)

        XCTAssertTrue(panel.applySelectionMask("*.jpg", mode: .replace))
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.selection, try maskIDs(["keep-b.jpg", "keep-c.jpg"], in: panel), "Replace still clears hidden selections")
    }
}
