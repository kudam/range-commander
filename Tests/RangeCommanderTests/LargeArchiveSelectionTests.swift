import Foundation
import XCTest
import ZIPFoundation
@testable import RangeCommander

@MainActor
final class LargeArchiveSelectionTests: XCTestCase {
    private func fixture(_ count: Int, folders: Bool = false, link: Bool = false) async throws -> AppModel {
        let defaults = try isolatedTestDefaults()
        let url = defaults.directory.appendingPathComponent("selection.zip")
        do {
            let zip = try Archive(url: url, accessMode: .create)
            for i in 1...count {
                try zip.addEntry(with: folders ? "folder\(i)/child" : "file\(i).txt", type: .file,
                                 uncompressedSize: Int64(1)) { _, _ in Data([1]) }
            }
            if link {
                try zip.addEntry(with: "link", type: .symlink, uncompressedSize: Int64(9)) { _, _ in Data("file1.txt".utf8) }
            }
        }
        let model = AppModel(userDefaults: defaults.defaults)
        let panel = model.active
        for _ in 0..<500 where panel.isLoading || model.inactive.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        panel.quickSearchAnnouncer = { _ in }
        XCTAssertFalse(panel.isLoading || model.inactive.isLoading)
        panel.enterArchive(at: url)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<1000 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(browser.items.count, count + (link ? 1 : 0))
        return model
    }

    private func check(_ panel: PanelModel, reads expected: Int, line: UInt = #line,
                       _ action: () throws -> Void) throws {
        let browser = try XCTUnwrap(panel.archiveBrowser)
        var reads = 0, builds = 0
        browser.visibleItemsRead = { reads += 1 }
        panel.visibleArchiveRowsBuilt = { builds += 1 }
        defer {
            browser.visibleItemsRead = nil
            panel.visibleArchiveRowsBuilt = nil
        }
        try action()
        XCTAssertEqual(reads, expected, "Listing reads for \(browser.items.count) rows", line: line)
        XCTAssertEqual(builds, 0, "Sorted listings", line: line)
    }

    func testSelectionChecksAndExtraction() async throws {
        for count in [100, 1000] {
            let model = try await fixture(count)
            let panel = model.active
            let browser = try XCTUnwrap(panel.archiveBrowser)
            let items = browser.items
            for selected in [Array(items.suffix(1)), items] {
                panel.archiveSelection = Set(selected.map(\.path))
                try check(panel, reads: 2) { XCTAssertTrue(model.canInvokeCopySelection) }
                try check(panel, reads: 2) { XCTAssertNil(model.archiveExtractionUnavailableReason) }
                try check(panel, reads: 1) { XCTAssertEqual(panel.visibleSelectedItemCount, selected.count) }
                try check(panel, reads: 1) { XCTAssertEqual(panel.selectionSummary.knownFileBytes, Int64(selected.count)) }
                let paths = selected.reversed().map(\.name)
                try check(panel, reads: 1) {
                    XCTAssertEqual(try browser.extractionMembers(for: selected).map(\.path), paths)
                }
                try check(panel, reads: 3) {
                    let destination = browser.archiveURL.deletingLastPathComponent()
                    XCTAssertEqual(try model.prepareArchiveSelectionExtraction(destination: destination).paths, paths.sorted())
                }
            }
        }
    }

    func testExtractionRejectsChangedItemWithSamePath() async throws {
        let model = try await fixture(1)
        let browser = try XCTUnwrap(model.active.archiveBrowser)
        let item = try XCTUnwrap(browser.items.first)
        let changed = ArchiveItem(path: item.path, name: item.name, kind: item.kind, size: item.size + 1, modified: item.modified)
        XCTAssertThrowsError(try browser.extractionMembers(for: [changed])) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .copySelection)
        }
    }

    func testOpenLastFolder() async throws {
        for count in [100, 1000] {
            let model = try await fixture(count, folders: true)
            let panel = model.active
            let browser = try XCTUnwrap(panel.archiveBrowser)
            let last = try XCTUnwrap(browser.items.last)
            panel.archiveSelection = [last.path]
            XCTAssertEqual(panel.selectionSummary.folderCount, 1)
            XCTAssertNil(model.archiveExtractionUnavailableReason)
            try check(panel, reads: 2) { panel.openArchiveSelection() }
            XCTAssertEqual(browser.currentPathComponents, [last.name])
            XCTAssertTrue(panel.archiveSelection.isEmpty)
        }
    }

    func testFilteredSummaryAndAvailabilityAcrossSortOrders() async throws {
        let model = try await fixture(3, link: true)
        let panel = model.active
        let browser = try XCTUnwrap(panel.archiveBrowser)
        let unavailable = L10n.string("archive.selected.unavailable")
        try check(panel, reads: 0) { XCTAssertEqual(model.archiveExtractionUnavailableReason, unavailable) }
        panel.archiveSelection = Set(browser.items.map(\.path))
        XCTAssertEqual(model.archiveExtractionUnavailableReason, unavailable)
        XCTAssertEqual(panel.selectionSummary.unavailableCount, 1)
        panel.quickSearchQuery = "file"
        for ascending in [true, false] {
            panel.setArchiveSortOrder(for: .name, ascending: ascending)
            let files = browser.items.filter { $0.kind == .file }
            XCTAssertEqual(panel.visibleArchiveRows.map(\.archivePath), (ascending ? files : Array(files.reversed())).map(\.path))
            XCTAssertEqual(panel.visibleArchiveSelection, Set(files.map(\.path)))
            XCTAssertEqual(panel.visibleArchiveItemCount, 3)
            XCTAssertEqual(panel.visibleSelectedItemCount, 3)
            XCTAssertEqual(panel.selectionSummary.hiddenCount, 1)
            XCTAssertEqual(panel.selectionSummary.knownFileBytes, 3)
            XCTAssertNil(model.archiveExtractionUnavailableReason)
        }
    }
}
