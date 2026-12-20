import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

final class FileMutationFootprintTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

    func testSamePathAncestorsAndDescendantsConflictInBothDirections() {
        let tree = FileMutationFootprint([url("/fixture/source/tree")])
        for path in ["/fixture/source/tree", "/fixture/source", "/fixture/source/tree/nested/file", "/"] {
            let other = FileMutationFootprint([url(path)])
            XCTAssertNotNil(tree.firstConflict(with: other), path)
            XCTAssertNotNil(other.firstConflict(with: tree), path)
        }
    }

    func testSiblingsAndStringPrefixesDoNotConflict() {
        let tree = FileMutationFootprint([url("/fixture/source/tree")])
        for path in ["/fixture/source/tree-other", "/fixture/source/sibling", "/fixture/elsewhere/file"] {
            XCTAssertNil(tree.firstConflict(with: FileMutationFootprint([url(path)])), path)
        }
    }

    func testSourceAndDestinationAreBothReserved() {
        let operation = FileMutationFootprint([url("/fixture/from/a"), url("/fixture/to")])
        XCTAssertNotNil(operation.firstConflict(with: FileMutationFootprint([url("/fixture/from/a/child")])))
        XCTAssertNotNil(operation.firstConflict(with: FileMutationFootprint([url("/fixture/to/new-name")])))
        XCTAssertNil(operation.firstConflict(with: FileMutationFootprint([url("/fixture/from/b")])))
    }

    func testCaseUnicodeAndDotComponentsCannotBypassReservation() {
        let operation = FileMutationFootprint([url("/fixture/Caf\u{00e9}/Tree")])
        let alias = FileMutationFootprint([url("/fixture/cafe\u{0301}/unused/../tree/child")])
        XCTAssertNotNil(operation.firstConflict(with: alias))
    }

    func testSymlinkAliasesAndHardLinksCannotBypassReservation() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        let operation = FileMutationFootprint([source])
        XCTAssertNotNil(operation.firstConflict(with: FileMutationFootprint([alias.appendingPathComponent("new-file")])))
        let file = source.appendingPathComponent("file")
        let hardLink = root.appendingPathComponent("hard-link")
        try Data("same inode".utf8).write(to: file)
        try FileManager.default.linkItem(at: file, to: hardLink)
        XCTAssertNotNil(FileMutationFootprint([file]).firstConflict(with: FileMutationFootprint([hardLink])))
    }

    @MainActor
    func testCopyAsReservesDestinationRoot() {
        let request = QueuedFileOperation(kind: .copy, sources: [url("/fixture/source")],
                                          targetDirectory: url("/fixture/target"), destinationName: "renamed")
        XCTAssertNotNil(request.mutationFootprint.firstConflict(with: FileMutationFootprint([url("/fixture/target/renamed")])))
        XCTAssertNil(request.mutationFootprint.firstConflict(with: FileMutationFootprint([url("/fixture/unrelated")])))
    }
}
