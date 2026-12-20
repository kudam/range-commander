import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Permanent deletion of links, and in folders opened through links. Every call gets its own list
/// of volumes, which contains only "/" and folders of the test. Without the fix for #166 the same
/// tests compile, and they also can't delete anything outside of their fixture.
final class PermanentDeletionLinkTests: XCTestCase {
    // MARK: What gets deleted

    func testBrokenLinkInAnOrdinaryFolder() throws {
        let f = try fixture()
        try verifyDeletion(f, opened: f.folder("left"), kinds: [.broken, .brokenRelative])
    }

    func testOrdinaryFolder() throws {
        let f = try fixture()
        try verifyDeletion(f, opened: f.folder("left"), kinds: [.file, .folder])
    }

    func testFolderOpenedThroughALink() throws {
        for isDirectory in [false, true] {
            let f = try fixture()
            try f.symlink("left", at: f.url("open"))
            try verifyDeletion(f, opened: URL(fileURLWithPath: f.url("open").path, isDirectory: isDirectory),
                               kinds: LinkKind.allCases)
        }
        let f = try fixture()
        try f.symlink(f.url("left").path, at: f.url("second"))
        try f.symlink("second", at: f.url("open"))
        try verifyDeletion(f, opened: f.folder("open"), kinds: LinkKind.allCases)
    }

    func testFolderBehindAParentLink() throws {
        let f = try fixture()
        try f.symlink(f.root.path, at: f.url("parent"))
        try verifyDeletion(f, opened: f.folder("parent/left"), kinds: [.file, .folder])
    }

    /// A URL of a link to a folder can end with a slash, which makes most calls follow the link.
    func testLinkToAFolderWithADirectoryURL() throws {
        let f = try fixture(), link = try f.makeLink(.folder)
        let before = f.tree
        let source = URL(fileURLWithPath: link.path, isDirectory: true)
        let snapshot = try prepare(f.folder("left"), [source])
        try remove(snapshot, from: f.folder("left"), in: f)
        XCTAssertEqual(f.tree, before.filter { $0.key != "left/link" })
    }

    // MARK: Changes after the preparation

    func testChangedLinkStopsBeforeTheFirstDeletion() throws {
        for change in Change.link {
            let f = try fixture(), opened = try makeItems(f, openedBy: change)
            let snapshot = try prepare(opened, items(in: opened))
            try change.apply(f)
            let before = f.tree
            // The opened folder itself is refused, not just one of its items.
            XCTAssertThrowsError(try remove(snapshot, from: opened, in: f), "\(change)") { assertUnsafe($0, opened.path) }
            XCTAssertEqual(f.tree, before, "\(change)")
        }
    }

    func testChangedParentLinkOrFolderStopsBeforeTheFirstDeletion() throws {
        for change in Change.parentLinkOrFolder {
            let f = try fixture(), opened = try makeItems(f, openedBy: change)
            let snapshot = try prepare(opened, items(in: opened))
            try change.apply(f)
            let before = f.tree
            // The opened folder itself is refused, not just one of its items.
            XCTAssertThrowsError(try remove(snapshot, from: opened, in: f), "\(change)") { assertUnsafe($0, opened.path) }
            XCTAssertEqual(f.tree, before, "\(change)")
        }
    }

    func testChangedTargetStopsBeforeTheFirstDeletion() throws {
        for (name, change) in targetChanges {
            for link in [false, true] {
                let f = try fixture()
                if link { try f.symlink("left", at: f.url("open")) }
                let opened = f.folder(link ? "open" : "left")
                try makeItems(f)
                let snapshot = try prepare(opened, items(in: opened))
                try change(f)
                let before = f.tree
                XCTAssertThrowsError(try remove(snapshot, from: opened, in: f), name) { error in
                    assertFailure(error, completed: [], remaining: self.items(in: opened), name)
                }
                XCTAssertEqual(f.tree, before, name)
            }
        }
    }

    // MARK: Changes between two deletions

    /// The list of volumes is read again after the long comparison of the second item, so it is a
    /// place where the test can change the folder. Only the checks that follow can notice it.
    func testChangedLinkStopsBeforeTheNextDeletion() throws {
        for change in Change.link { try verifyChangeBetweenDeletions(change) }
    }

    func testChangedParentLinkOrFolderStopsBeforeTheNextDeletion() throws {
        for change in Change.parentLinkOrFolder { try verifyChangeBetweenDeletions(change) }
    }

    func testReplacedTargetStopsBeforeTheNextDeletion() throws {
        let f = try fixture(), opened = f.folder("left")
        try makeItems(f)
        let snapshot = try prepare(opened, items(in: opened))
        var expected: LinkTree?
        XCTAssertThrowsError(try remove(snapshot, from: opened, in: f, afterFirst: {
            try f.write("replacement", to: "replacement")
            XCTAssertEqual(rename(f.url("replacement").path, f.url("left/b").path), 0)
            expected = f.tree
        })) { assertFailure($0, completed: [f.url("left/a")], remaining: [f.url("left/b"), f.url("left/c")]) }
        XCTAssertNotNil(expected, "The volumes were not checked again")
        XCTAssertEqual(f.tree, expected ?? [:])
    }

    /// No replaced dependency here: the opened link leads through the first deleted item.
    func testDeletionThatBreaksTheOpenedPathStops() throws {
        for opensParent in [false, true] {
            let f = try fixture()
            try makeItems(f)
            try f.symlink(opensParent ? f.root.path : f.url("left").path, at: f.url("left/a/back"))
            try f.symlink("left/a/back", at: f.url("open"))
            let opened = f.folder(opensParent ? "open/left" : "open")
            let before = f.tree
            let snapshot = try prepare(opened, items(in: opened))
            XCTAssertThrowsError(try remove(snapshot, from: opened, in: f)) {
                assertFailure($0, completed: [self.items(in: opened)[0]], remaining: Array(self.items(in: opened).dropFirst()))
            }
            XCTAssertEqual(f.tree, before.filter { !($0.key == "left/a" || $0.key.hasPrefix("left/a/")) })
        }
    }

    // MARK: Volumes

    func testVolumeRootIsNeverDeleted() throws {
        // The kernel lists real paths.
        try verifyVolumeRoot(opened: "left")
    }

    func testVolumeRootBehindALinkIsNeverDeleted() throws {
        try verifyVolumeRoot(opened: "parent/left")
        try verifyVolumeRoot(opened: "open")
    }

    func testUnreadableVolumeListStopsTheDeletion() throws {
        let f = try fixture(), opened = f.folder("left")
        try makeItems(f)
        let snapshot = try prepare(opened, items(in: opened))
        let before = f.tree
        XCTAssertTrue(PermanentFileDeletion.isMountedVolumeRoot(f.url("left/a"), mounts: { throw InjectedLinkError() }))
        XCTAssertFalse(PermanentFileDeletion.isMountedVolumeRoot(f.url("left/a"), mounts: { self.volumes([f.root]) }))
        XCTAssertThrowsError(try PermanentFileDeletion.remove(
            snapshot.targets, from: opened, expectedRootIdentity: snapshot.rootIdentity,
            mounts: { throw InjectedLinkError() }
        ))
        XCTAssertEqual(f.tree, before)
    }

    func testVolumeListThatBecomesUnreadableStopsBeforeTheNextDeletion() throws {
        let f = try fixture(), opened = f.folder("left")
        try makeItems(f)
        let snapshot = try prepare(opened, items(in: opened)), before = f.tree
        XCTAssertThrowsError(try remove(snapshot, from: opened, in: f, afterFirst: { throw InjectedLinkError() })) {
            assertFailure($0, completed: [f.url("left/a")], remaining: [f.url("left/b"), f.url("left/c")])
        }
        XCTAssertEqual(f.tree, before.filter { !$0.key.hasPrefix("left/a") })
    }

    // MARK: Preparation

    /// Preparation only, and only with a name that does not exist. Nothing in "/" is ever opened.
    func testLinkToTheStartupDiskIsRefused() throws {
        let f = try fixture(), name = "range-commander-missing-\(UUID())"
        try f.symlink("/", at: f.url("open"))
        defer { unlink(f.url("open").path) }
        try f.symlink("open", at: f.url("second"))
        for opened in [f.folder("open"), f.folder("second"), URL(fileURLWithPath: "/", isDirectory: true)] {
            let source = URL(fileURLWithPath: opened.path + "/" + name, isDirectory: false)
            XCTAssertThrowsError(try prepare(opened, [source])) { assertUnsafe($0, opened.path) }
        }
    }

    func testOpenedItemMustLeadToAFolder() throws {
        let f = try fixture()
        try f.symlink("targets/file", at: f.url("file"))
        try f.symlink("targets/missing", at: f.url("broken"))
        for opened in [f.folder("file"), f.folder("broken"), f.folder("targets/file"), f.folder("targets/missing")] {
            XCTAssertThrowsError(try prepare(opened, [opened.appendingPathComponent("item", isDirectory: false)]))
        }
    }

    func testItemFromAnotherFolderIsRefused() throws {
        for path in ["left", "open"] {
            let f = try fixture(), opened = f.folder(path)
            try makeItems(f)
            try f.write("other", to: "right/other")
            try f.symlink("left", at: f.url("open"))
            let before = f.tree
            for source in [f.url("right/other"), f.url("left/a/child"), f.url("left"), f.url("left/../right/other"),
                           f.url(path == "left" ? "open/b" : "left/b")] {
                XCTAssertThrowsError(try prepare(opened, [f.url(path + "/b"), source])) { assertUnsafe($0, opened.path) }
            }
            XCTAssertThrowsError(try PermanentFileDeletion.remove(
                [.capture(f.url("right/other"))], from: opened, expectedRootIdentity: .capture(at: opened),
                mounts: { self.volumes([f.root]) }))
            XCTAssertEqual(f.tree, before)
        }
    }

    /// Both items are still as confirmed, and both have the same opened folder, but the real folders differ.
    func testItemsFromTwoRealFoldersAreRefused() throws {
        let f = try fixture(), opened = f.folder("open")
        try f.write("left", to: "left/a")
        try f.write("right", to: "right/b")
        try f.symlink("left", at: opened)
        let first = try ConfirmedDeletionTarget.capture(f.url("open/a"))
        try f.symlink("right", at: f.url("new"))
        XCTAssertEqual(rename(f.url("new").path, opened.path), 0)
        let second = try ConfirmedDeletionTarget.capture(f.url("open/b"))
        let before = f.tree, identity = try FileObjectIdentity.capture(at: opened)
        for targets in [[first, second], [second, first]] {
            XCTAssertThrowsError(try PermanentFileDeletion.remove(
                targets, from: opened, expectedRootIdentity: identity, mounts: { self.volumes([f.root]) }))
            XCTAssertEqual(f.tree, before)
        }
    }

    func testRemoteRootContainsTheRealFolder() throws {
        let f = try fixture(), share = f.folder("share")
        try FileManager.default.createDirectory(at: f.url("share/folder"), withIntermediateDirectories: true)
        try f.write("inside", to: "share/folder/item")
        try f.write("outside", to: "left/item")
        try f.symlink("folder", at: f.url("share/inside"))
        try f.symlink("../left", at: f.url("share/outside"))
        try f.symlink("..", at: f.url("share/parent"))
        let before = f.tree
        for path in ["share/outside", "share/parent/left", "left"] {
            XCTAssertThrowsError(try prepare(f.folder(path), [f.url(path + "/item")], remoteRoot: share)) {
                XCTAssertEqual($0 as? SMBConnectionError, .pathEscapesMount, path)
            }
        }
        XCTAssertEqual(f.tree, before)
        let opened = f.folder("share/inside")
        try remove(prepare(opened, [f.url("share/inside/item")], remoteRoot: share), from: opened, in: f)
        XCTAssertEqual(f.tree, before.filter { $0.key != "share/folder/item" })
    }

    /// A broken link leads nowhere, so it can be deleted whatever it points to.
    func testBrokenLinkOnAShareCanPointOutOfIt() throws {
        let f = try fixture(), share = f.folder("left")
        try f.write("inside", to: "left/file")
        try f.symlink("file", at: f.url("left/inside"))
        let links = try [LinkKind.broken, .brokenRelative].map { try f.makeLink($0, named: "\($0)") } + [f.url("left/inside")]
        let before = f.tree
        try remove(prepare(share, links, remoteRoot: share), from: share, in: f)
        XCTAssertEqual(f.tree, before.filter { !$0.key.hasPrefix("left/") || $0.key == "left/file" })
    }

    /// This was refused before, so it stays refused, also in a folder opened through a link.
    func testLinkThatLeadsOutOfAShareIsRefused() throws {
        for kind in [LinkKind.file, .folder] {
            let f = try fixture(), larger = URL(fileURLWithPath: f.root.path, isDirectory: true)
            try FileManager.default.createDirectory(at: f.url("left/share"), withIntermediateDirectories: false)
            try f.makeLink(kind, named: "share/link")
            try f.write("inside", to: "left/share/item")
            try f.symlink(".", at: f.url("left/share/open"))
            let before = f.tree, root = f.folder("left/share")
            for path in ["left/share", "left/share/open"] {
                XCTAssertThrowsError(try prepare(f.folder(path), [f.url(path + "/item"), f.url(path + "/link")], remoteRoot: root)) {
                    XCTAssertEqual($0 as? SMBConnectionError, .pathEscapesMount, "\(kind), \(path)")
                }
            }
            // The same link is inside a larger share.
            XCTAssertNoThrow(try prepare(root, [f.url("left/share/link")], remoteRoot: larger), "\(kind)")
            XCTAssertEqual(f.tree, before)
        }
    }

    // MARK: Helpers

    /// Changes of what the opened path leads to. The folder "left" holds the items "a", "b" and "c".
    private enum Change {
        /// The same text, so it still leads to the same folder.
        case sameLink
        case linkToAnotherFolder, linkToFolder, linkRemoved
        case parentLinkToAnotherFolder
        /// The folder is still the same, but it is somewhere else.
        case parentLinkToMovedFolder
        /// The new folder holds the confirmed items themselves, so only its own identity differs.
        case folder, folderBehindLink

        static let link: [Change] = [.sameLink, .linkToAnotherFolder, .linkToFolder, .linkRemoved, .folderBehindLink]
        static let parentLinkOrFolder: [Change] = [.parentLinkToAnotherFolder, .parentLinkToMovedFolder, .folder]

        var opened: String {
            switch self {
            case .sameLink, .linkToAnotherFolder, .linkToFolder, .linkRemoved, .folderBehindLink: "open"
            case .parentLinkToAnotherFolder, .parentLinkToMovedFolder: "parent/left"
            case .folder: "left"
            }
        }

        func apply(_ f: LinkFixture) throws {
            let manager = FileManager.default
            func replaceLink(_ link: String, _ text: String) throws {
                try f.symlink(text, at: f.url("new-link"))
                guard rename(f.url("new-link").path, f.url(link).path) == 0 else { throw InjectedLinkError() }
            }
            func makeOther(_ folder: String) throws {
                try manager.createDirectory(at: f.url(folder), withIntermediateDirectories: true)
                for name in ["a", "b", "c"] { try f.write("foreign", to: folder + "/" + name) }
            }
            switch self {
            case .sameLink: try replaceLink("open", "left")
            case .linkToAnotherFolder:
                try makeOther("other")
                try replaceLink("open", "other")
            case .linkToFolder:
                guard unlink(f.url("open").path) == 0 else { throw InjectedLinkError() }
                try makeOther("open")
            case .linkRemoved: guard unlink(f.url("open").path) == 0 else { throw InjectedLinkError() }
            case .parentLinkToAnotherFolder:
                try makeOther("other/left")
                try replaceLink("parent", "other")
            case .parentLinkToMovedFolder:
                try manager.createDirectory(at: f.url("other"), withIntermediateDirectories: false)
                try manager.moveItem(at: f.url("left"), to: f.url("other/left"))
                try replaceLink("parent", "other")
            case .folder, .folderBehindLink:
                try manager.moveItem(at: f.url("left"), to: f.url("old"))
                try manager.createDirectory(at: f.url("left"), withIntermediateDirectories: false)
                for name in f.names("old") {
                    guard rename(f.url("old/" + name).path, f.url("left/" + name).path) == 0 else { throw InjectedLinkError() }
                }
                try f.write("foreign", to: "left/foreign")
            }
        }
    }

    private let targetChanges: [(String, (LinkFixture) throws -> Void)] = [
        ("changed file", { try Data("changed contents".utf8).write(to: $0.url("left/c")) }),
        ("new child", { try $0.write("new", to: "left/a/new") }),
        ("replaced link", { f in
            try f.symlink("missing", at: f.url("new-link"))
            XCTAssertEqual(rename(f.url("new-link").path, f.url("left/b").path), 0)
        }),
        ("missing", { XCTAssertEqual(unlink($0.url("left/c").path), 0) })
    ]

    private func fixture() throws -> LinkFixture {
        let fixture = try LinkFixture()
        addTeardownBlock { fixture.remove() }
        return fixture
    }

    /// A folder, a link to a file and a file. The link also works after its folder moves.
    private func makeItems(_ f: LinkFixture) throws {
        try FileManager.default.createDirectory(at: f.url("left/a"), withIntermediateDirectories: false)
        try f.write("child", to: "left/a/child")
        try f.symlink(f.url("targets/file").path, at: f.url("left/b"))
        try f.write("file", to: "left/c")
    }

    private func makeItems(_ f: LinkFixture, openedBy change: Change) throws -> URL {
        try makeItems(f)
        if change.opened == "open" { try f.symlink("left", at: f.url("open")) }
        if change.opened == "parent/left" { try f.symlink(".", at: f.url("parent")) }
        return f.folder(change.opened)
    }

    private func items(in folder: URL) -> [URL] {
        ["a", "b", "c"].map { URL(fileURLWithPath: folder.path + "/" + $0, isDirectory: false) }
    }

    private func prepare(_ root: URL, _ sources: [URL], remoteRoot: URL? = nil) throws -> PermanentDeletionSnapshot {
        try PermanentFileDeletion.captureSnapshot(root: root, sources: sources, remoteRoot: remoteRoot)
    }

    private func volumes(_ urls: [URL]) -> [MountedVolume] {
        ([URL(fileURLWithPath: "/", isDirectory: true)] + urls).map { MountedVolume(url: $0, source: "", isLocal: true) }
    }

    /// The only way to delete more than a single refused item here. `afterFirst` runs once, when the
    /// list of volumes is read after the first item was deleted.
    private func remove(_ snapshot: PermanentDeletionSnapshot, from root: URL, in f: LinkFixture,
                        volumeRoots: [URL] = [], afterFirst: (() throws -> Void)? = nil) throws {
        var action = afterFirst
        try PermanentFileDeletion.remove(
            snapshot.targets, from: root, expectedRootIdentity: snapshot.rootIdentity,
            mounts: {
                if let change = action, !f.exists(f.url("left/a")) {
                    action = nil
                    try change()
                }
                return self.volumes([f.root] + volumeRoots)
            })
    }

    private func verifyDeletion(_ f: LinkFixture, opened: URL, kinds: [LinkKind]) throws {
        try makeItems(f)
        for kind in kinds { try f.makeLink(kind, named: "\(kind)") }
        try f.write("neighbor", to: "left/neighbor")
        try f.symlink("missing", at: f.url("left/neighbor-link"))
        let before = f.tree
        let deleted = ["a", "b", "c"] + kinds.map { "\($0)" }
        let sources = deleted.map { URL(fileURLWithPath: opened.path + "/" + $0, isDirectory: false) }
        let snapshot = try prepare(opened, sources)
        XCTAssertEqual(snapshot.targets.map { shownPath($0.url) }, sources.map(shownPath))
        XCTAssertEqual(f.tree, before, "The preparation changed something")
        try remove(snapshot, from: opened, in: f)
        XCTAssertEqual(f.tree, before.filter { item in
            !deleted.contains { item.key == "left/" + $0 || item.key.hasPrefix("left/" + $0 + "/") }
        })
    }

    private func verifyChangeBetweenDeletions(_ change: Change) throws {
        let f = try fixture(), opened = try makeItems(f, openedBy: change)
        let snapshot = try prepare(opened, items(in: opened))
        var expected: LinkTree?
        XCTAssertThrowsError(try remove(snapshot, from: opened, in: f, afterFirst: {
            try change.apply(f)
            expected = f.tree
        }), "\(change)") {
            assertFailure($0, completed: [self.items(in: opened)[0]], remaining: Array(self.items(in: opened).dropFirst()), "\(change)")
        }
        XCTAssertNotNil(expected, "\(change): the volumes were not checked again")
        XCTAssertEqual(f.tree, expected ?? [:], "\(change)")
    }

    private func verifyVolumeRoot(opened path: String) throws {
        let f = try fixture(), opened = f.folder(path)
        try makeItems(f)
        try f.symlink(".", at: f.url("parent"))
        try f.symlink("left", at: f.url("open"))
        let before = f.tree
        // The volume is the last item, so the others are not deleted either.
        let sources = Array(items(in: opened).reversed())
        let snapshot = try prepare(opened, sources)
        XCTAssertThrowsError(try remove(snapshot, from: opened, in: f, volumeRoots: [f.url("left/a")]), path) {
            assertUnsafe($0, sources[2].path)
        }
        XCTAssertEqual(f.tree, before, path)
    }

    /// Foundation removes "/private" from some paths, but perhaps only if the item exists.
    private func shownPath(_ url: URL) -> String {
        url.path.hasPrefix("/private/") ? String(url.path.dropFirst("/private".count)) : url.path
    }

    private func assertUnsafe(_ error: Error, _ path: String, line: UInt = #line) {
        guard case .unsafeDestination(let url)? = error as? FileManagerError,
              shownPath(url) == shownPath(URL(fileURLWithPath: path)) else {
            return XCTFail("Unexpected error for \(path): \(error)", line: line)
        }
    }

    /// The paths are the ones that the user sees.
    private func assertFailure(_ error: Error, completed: [URL], remaining: [URL], _ message: String = "", line: UInt = #line) {
        guard let failure = error as? PermanentDeletionFailure else {
            return XCTFail("\(message): unexpected error \(error)", line: line)
        }
        XCTAssertEqual(failure.completed.map(shownPath), completed.map(shownPath), message, line: line)
        XCTAssertEqual(failure.remaining.map(shownPath), remaining.map(shownPath), message, line: line)
    }
}
