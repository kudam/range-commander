import XCTest
@testable import RangeCommander

final class SingleRenameSelectionTests: XCTestCase {
    func testInitialSelection() {
        for (name, directory, expected) in [
            ("alpha.txt", false, "alpha"), ("archive.tar.gz", false, "archive.tar"),
            ("folder.txt", true, "folder.txt"), ("README", false, "README"),
            (".gitignore", false, ".gitignore"), ("žluť.txt", false, "žluť"),
            ("name.", false, "name.")
        ] {
            XCTAssertEqual(String(name[SingleRenameSheet.initialSelection(name: name, isDirectory: directory)]), expected)
        }
    }
}
