import XCTest
import UniformTypeIdentifiers
@testable import RangeCommander

final class FileKindTests: XCTestCase {
    func testExtensionsAndFallback() {
        func entry(_ name: String, directory: Bool = false, override: String? = nil) -> FileEntry {
            FileEntry(remoteURL: URL(fileURLWithPath: "/tmp/\(name)"), name: name, isDirectory: directory, size: 0, modified: nil, displayKind: override)
        }
        XCTAssertEqual(entry("alpha.txt").kind, L10n.string("file.plainText"))
        XCTAssertEqual(entry("bytes.bin").kind, L10n.string("file.binary"))
        XCTAssertEqual(entry("x.rcunknownxyz").kind, L10n.string("file.extension", "RCUNKNOWNXYZ"))
        XCTAssertEqual(entry("README").kind, L10n.string("file.file"))
        XCTAssertEqual(entry("folder", directory: true).kind, L10n.string("file.directory"))
        XCTAssertEqual(entry("file.pdf", override: "Custom").kind, "Custom")
    }
    func testLocalListingKindsAndSorting() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a.txt", "b.TXT", "c.rcunknownxyz", "d.zip"] {
            XCTAssertTrue(FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: Data()))
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder.txt"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: root.appendingPathComponent("a.txt"))
        let entries = try DirectoryReader().read(root, showHidden: false)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["a.txt"]?.displayKind, L10n.string("file.plainText"))
        XCTAssertEqual(byName["a.txt"]?.displayKind, byName["b.TXT"]?.displayKind)
        XCTAssertEqual(byName["c.rcunknownxyz"]?.displayKind, L10n.string("file.extension", "RCUNKNOWNXYZ"))
        XCTAssertEqual(byName["folder.txt"]?.displayKind, L10n.string("file.directory"))
        XCTAssertEqual(byName["link.txt"]?.displayKind, L10n.string("file.link"))
        let sorted = FileEntrySorting.sorted(entries, by: FileSortOrder(key: .kind, ascending: true))
        let files = sorted.filter { !$0.isDirectory }
        for (left, right) in zip(files, files.dropFirst()) {
            XCTAssertNotEqual(left.displayKind.localizedStandardCompare(right.displayKind), .orderedDescending)
        }
    }

}
