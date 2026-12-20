import AppKit
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Parts of a move to another volume. Every test here works on the local volume. Nothing here can
/// reach the Trash: no code under test calls it, and `TreeMove` has one that only fails the test.
@MainActor
final class VolumeMoveTests: XCTestCase {
    private let fat = VerifiedTree.Volume(type: "exfat", storage: .attributeFiles)
    private let network = VerifiedTree.Volume(type: "smbfs", storage: .supported)

    // MARK: Attributes that fail

    /// A move may leave out only two attributes, so it has to know which one failed. New items in
    /// `target` inherit an entry that refuses every attribute. Nothing is replaced here.
    func testCopyfileNamesTheAttributeThatFailed() throws {
        let root = try fixtureRoot(), target = root.appendingPathComponent("target")
        let names = ["com.apple.macl", "com.apple.provenance", "com.apple.metadata:_kMDItemUserTags", "com.example.rc"]
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        setACL("deny,file_inherit,directory_inherit,only_inherit:writeextattr", at: target)
        for kind in ["file", "empty", "folder", "recursive folder"] {
            let source = root.appendingPathComponent(kind).path, copy = target.appendingPathComponent(kind).path
            let isFolder = kind.hasSuffix("folder")
            if isFolder { XCTAssertEqual(mkdir(source, 0o755), 0) } else { try put(source, kind == "file" ? "contents" : "") }
            for name in names { XCTAssertEqual(setxattr(source, name, "0123456789a", 11, 0, XATTR_NOFOLLOW), 0, name) }
            let log = AttributeLog(), state = copyfile_state_alloc()
            defer { copyfile_state_free(state) }
            let callback: copyfile_callback_t = { what, stage, state, _, _, context in
                let code = errno
                var name: UnsafeMutablePointer<CChar>?
                let result = copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name)
                Unmanaged<AttributeLog>.fromOpaque(context!).takeUnretainedValue()
                    .add(what, stage, result == 0 ? name.map { String(cString: $0) } : "failed", code)
                return COPYFILE_CONTINUE
            }
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(log).toOpaque())
            if kind == "recursive folder" {
                XCTAssertEqual(copyfile(source, copy, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE
                    | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST)), 0, kind)
            } else {
                if isFolder { XCTAssertEqual(mkdir(copy, 0o755), 0) }
                let opened = open(source, O_RDONLY | O_NOFOLLOW)
                let created = isFolder ? open(copy, O_RDONLY | O_DIRECTORY) : open(copy, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                XCTAssertTrue(created >= 0 && opened >= 0, kind)
                XCTAssertEqual(fcopyfile(opened, created, state, copyfile_flags_t(isFolder ? COPYFILE_METADATA : COPYFILE_ALL)),
                               0, kind)
                close(opened)
                close(created)
            }
            for name in names {
                XCTAssertTrue(log.lines.contains("\(COPYFILE_COPY_XATTR) \(COPYFILE_ERR) \(name) \(EACCES)"),
                              "\(kind) \(name): \(log.lines)")
            }
        }
    }

    /// Only the two exact names may be missing from a copy, and only from the copy of a move.
    func testOnlyTwoSystemAttributesMayFail() throws {
        for (names, isAllowed) in [(["com.apple.macl"], true), (["com.apple.provenance"], true),
                                   (["com.apple.macl", "com.apple.provenance"], true), (["com.apple.macl.other"], false),
                                   (["com.apple.mac"], false), (["com.apple.provenance", "com.example.rc"], false),
                                   ([XATTR_RESOURCEFORK_NAME], false)] {
            for kind in ["file", "empty", "folder", "nested file"] {
                let move = try fixture(), description = "\(kind) \(names)"
                let isFolder = kind == "folder" || kind == "nested file"
                if isFolder { XCTAssertEqual(mkdir(move.item, 0o755), 0) }
                let marked = kind == "nested file" ? move.item + "/child" : move.item
                if kind != "folder" { try put(marked, kind == "empty" ? "" : "contents") }
                guard !(kind == "folder" && names == [XATTR_RESOURCEFORK_NAME]) else { continue }
                for name in names { XCTAssertEqual(setxattr(marked, name, "0123456789a", 11, 0, 0), 0, "\(description) \(errno)") }
                let tree = try move.list(), before = try treeState(move.source.url.path)
                setACL("deny,file_inherit,directory_inherit,only_inherit:writeextattr", at: move.target.url)
                let error = thrown { try move.copyWithoutVerifying(tree) }
                setACL(nil, at: move.target.url)
                if isAllowed {
                    XCTAssertNil(error, "\(description): \(text(error))")
                    XCTAssertEqual(contents(URL(exactPath: move.copy)), contents(URL(exactPath: move.item)), description)
                } else {
                    XCTAssertEqual(text(error), text(FileManagerError.copyFailed(URL(exactPath: marked), EACCES)), description)
                }
                XCTAssertTrue(move.discardCopy(), description)
                XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
                XCTAssertEqual(try treeState(move.source.url.path), before, description)
            }
        }
    }

    /// Any of the two attributes can be only on one side, but every other one must be on both.
    func testSystemAttributesAreNotComparedWithTheCopy() throws {
        XCTAssertEqual(VerifiedTree.systemAttributes, [Array("com.apple.macl".utf8), Array("com.apple.provenance".utf8)])
        for (name, isIgnored) in [("com.apple.macl", true), ("com.apple.provenance", true), ("com.example.rc", false)] {
            for isInSource in [true, false] {
                let move = try fixture(), description = "\(name) only in the \(isInSource ? "source" : "copy")"
                try put(move.item, "contents")
                let plain = try move.copy(try move.list())
                let changed = isInSource ? move.item : move.copy, original = attributes(changed)[name]
                XCTAssertEqual(setxattr(changed, name, "value", 5, 0, 0), 0, "\(errno)")
                let source = try move.list(), copy = try move.listCopy(of: source)
                let values = [move.item, move.copy].map { attributes($0)[name] }
                if name == "com.apple.provenance", values[0] == values[1] {
                    // The system sets this one itself and ignores both calls, so it is the same on both sides.
                    XCTAssertEqual(values.map { $0?.count }, [11, 11], description)
                    XCTAssertEqual(attributes(changed)[name], original, description)
                    let removed = removexattr(changed, name, 0) == 0 ? 0 : errno
                    print("VOLUMEMOVE provenance is \(attributes(changed)[name]?.count ?? -1) bytes after setxattr, removexattr \(removed)")
                    XCTAssertEqual([move.item, move.copy].map { attributes($0)[name] }, [original, original], description)
                    XCTAssertEqual(text(thrown { try source.requireComplete(copy) }), "no error", description)
                } else {
                    let sizes = [source, copy].map { $0.root.details.attributes[Array(name.utf8)] }
                    XCTAssertNotEqual(sizes[0], sizes[1], description)
                    let error = thrown { try source.requireComplete(copy) }
                    XCTAssertEqual(text(error), isIgnored ? "no error"
                        : text(FileManagerError.copyFailed(URL(exactPath: move.item), ENOTSUP)), description)
                    // A list of the same item always compares them.
                    if !isInSource {
                        XCTAssertEqual(text(thrown { try plain.requireUnchanged() }),
                                       text(FileManagerError.itemChangedSinceOperation(URL(exactPath: move.copy))), description)
                    }
                }
            }
        }
    }

    // MARK: Listing

    func testListHasTheExactItemsAndReadsNothingElse() throws {
        let move = try fixture()
        try makeMovableTree(at: move.item)
        let before = try treeState(move.source.url.path)
        var entries = 0
        let tree = try VerifiedTree("item", in: move.source, on: move.sourceVolume, requiresRemoval: true, onEntry: { entries += 1 })
        var found: [String: VerifiedTree.Item] = [:], order: [String] = []
        func visit(_ item: VerifiedTree.Item, _ path: String) {
            found["item" + escaped(path)] = item
            for child in item.children { visit(child, path + "/" + child.name) }
            order.append(path)
            XCTAssertTrue(tree.item(at: move.item + path) === item, path)
        }
        visit(tree.root, "")
        XCTAssertEqual(Set(found.keys), Set(before.keys.filter { $0.hasPrefix("item") }))
        XCTAssertEqual(entries, found.count)
        XCTAssertNil(tree.item(at: move.item + "x"))
        XCTAssertNil(tree.item(at: move.item + "/fil"))
        XCTAssertNil(tree.item(at: move.source.url.path))
        // The same name in the other form is another path.
        XCTAssertNotNil(tree.item(at: move.item + "/" + "příliš".precomposedStringWithCanonicalMapping))
        XCTAssertNil(tree.item(at: move.item + "/" + "příliš".decomposedStringWithCanonicalMapping))

        let file = try XCTUnwrap(found["item/file"])
        XCTAssertEqual(file.details.attributes[Array("com.example.rc".utf8)], 5)
        XCTAssertEqual(file.details.attributes[Array(XATTR_RESOURCEFORK_NAME.utf8)], 3_000)
        XCTAssertEqual(file.details.accessList, [["ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C", "allow", "read"]])
        XCTAssertEqual(found["item/empty 1"]?.details.accessList, [])
        XCTAssertEqual(found["item/marked"]?.details.quarantine, Data(quarantine.utf8))
        XCTAssertNil(file.details.quarantine)
        XCTAssertEqual(found["item/broken link"]?.details.link, Array("missing/ž".utf8CString.dropLast()))
        XCTAssertEqual(found["item/hard 1"]?.state.identity, found["item/hard 2"]?.state.identity)
        XCTAssertEqual(tree.size, found.values.reduce(0) { $0 + ($1.kind == mode_t(S_IFREG) ? $1.state.size : 0) })

        for _ in 0..<2 { try tree.requireUnchanged(requiresRemoval: true) }
        // A cancellation stops the list, but it is never checked without `onEntry`.
        XCTAssertTrue(thrown { try tree.requireUnchanged(onEntry: { throw CancellationError() }) } is CancellationError)
        XCTAssertEqual(try treeState(move.source.url.path), before)
    }

    func testListRefusesWhatCannotMove() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores permissions")
        typealias Case = (name: String, prepare: (TreeMove) throws -> Void, error: (TreeMove) -> FileManagerError)
        func url(_ move: TreeMove, _ path: String) -> URL { URL(exactPath: move.item + path) }
        let cases: [Case] = [
            ("pipe", { XCTAssertEqual(mkfifo($0.item + "/sub/pipe", 0o600), 0) }, { .unsupportedItem(url($0, "/sub/pipe")) }),
            ("root pipe", { XCTAssertEqual(rename($0.item, $0.item + "-"), 0); XCTAssertEqual(mkfifo($0.item, 0o600), 0) },
             { .unsupportedItem(url($0, "")) }),
            ("locked file", { XCTAssertEqual(chflags($0.item + "/sub/child", UInt32(UF_IMMUTABLE)), 0) },
             { .moveFailed(url($0, "/sub/child"), EPERM) }),
            ("append-only file", { XCTAssertEqual(chflags($0.item + "/file", UInt32(UF_APPEND)), 0) },
             { .moveFailed(url($0, "/file"), EPERM) }),
            ("locked link", { XCTAssertEqual(lchflags($0.item + "/link", UInt32(UF_IMMUTABLE)), 0) },
             { .moveFailed(url($0, "/link"), EPERM) }),
            ("locked root", { XCTAssertEqual(chflags($0.item, UInt32(UF_IMMUTABLE)), 0) }, { .moveFailed(url($0, ""), EPERM) }),
            ("0555 folder with contents", { XCTAssertEqual(chmod($0.item + "/sub", 0o555), 0) },
             { .moveFailed(url($0, "/sub/child"), EACCES) }),
            ("0555 parent of the root", { XCTAssertEqual(chmod($0.source.url.path, 0o555), 0) },
             { .moveFailed(url($0, ""), EACCES) }),
            ("deny delete", { setACL("deny:delete", at: url($0, "/file")); setACL("deny:delete_child", at: url($0, "")) },
             { .moveFailed(url($0, "/empty"), EACCES) }),
            ("unreadable file", { XCTAssertEqual(chmod($0.item + "/file", 0), 0) }, { .readFailed(url($0, "/file"), EACCES) }),
            ("unreadable folder", { XCTAssertEqual(chmod($0.item + "/sub", 0o333), 0) }, { .readFailed(url($0, "/sub"), EACCES) }),
            ("missing", { XCTAssertEqual(rename($0.item, $0.item + "-"), 0) }, { .itemChangedSinceOperation(url($0, "")) })
        ]
        for (name, prepare, error) in cases {
            let move = try fixture()
            try makeSmallTree(at: move.item)
            try prepare(move)
            let before = try treeState(move.source.url.path)
            XCTAssertEqual(text(thrown { _ = try move.list() }), text(error(move)), name)
            XCTAssertEqual(try treeState(move.source.url.path), before, name)
        }
        // An empty read-only folder can be removed.
        let move = try fixture()
        XCTAssertEqual(mkdir(move.item, 0o555), 0)
        _ = try move.list()
        let readOnly = VerifiedTree.Volume(type: "apfs", storage: .supported, isReadOnly: true)
        XCTAssertEqual(text(thrown { _ = try VerifiedTree("item", in: move.source, on: readOnly, requiresRemoval: true) }),
                       text(FileManagerError.moveFailed(URL(exactPath: move.item), EROFS)))
        XCTAssertNoThrow(try VerifiedTree("item", in: move.source, on: readOnly))
    }

    /// Only the names decide, because no volume here lists two equal ones.
    func testEqualNamesAreFoundByTheirBytes() {
        let composed = "é", decomposed = composed.decomposedStringWithCanonicalMapping
        var names = ["b", decomposed, "a", composed]
        XCTAssertNil(VerifiedTree.sortAndFindDuplicate(&names))
        XCTAssertEqual(names.map { Array($0.utf8) }, ["a", "b", decomposed, composed].map { Array($0.utf8) })
        names.append(decomposed)
        XCTAssertEqual(VerifiedTree.sortAndFindDuplicate(&names).map { Array($0.utf8) }, Array(decomposed.utf8))
        names = []
        XCTAssertNil(VerifiedTree.sortAndFindDuplicate(&names))
    }

    /// Checks every field alone against a table of what may be different.
    func testEveryFieldIsComparedExceptForAllowedDifferences() {
        let fields: [(name: String, change: (inout stat) -> Void)] = [
            ("device", { $0.st_dev += 1 }), ("inode", { $0.st_ino += 1 }), ("birth", { $0.st_birthtimespec.tv_nsec += 1 }),
            ("kind", { $0.st_mode = ($0.st_mode & 0o7777) | ($0.st_mode & S_IFMT == S_IFCHR ? S_IFIFO : S_IFCHR) }),
            ("mode", { $0.st_mode ^= 0o001 }), ("set-user-ID", { $0.st_mode ^= S_ISUID }), ("links", { $0.st_nlink += 1 }),
            ("owner", { $0.st_uid += 1 }), ("group", { $0.st_gid += 1 }), ("flags", { $0.st_flags ^= UInt32(UF_TRACKED) }),
            ("size", { $0.st_size += 1 }), ("modified", { $0.st_mtimespec.tv_sec += 1 }),
            ("modified ns", { $0.st_mtimespec.tv_nsec += 1 }), ("changed", { $0.st_ctimespec.tv_nsec += 1 })
        ]
        for type in ["apfs", "hfs", "exfat", "msdos", "smbfs", "nfs", "unknown"] {
            for (kind, size) in [(S_IFREG, 5), (S_IFREG, 0), (S_IFDIR, 64), (S_IFDIR, 0), (S_IFLNK, 5), (S_IFLNK, 0)] {
                for allowed in ["", "link", "emptied", "moved"] {
                    var ignored: Set<String> = []
                    if ["smbfs", "nfs", "unknown"].contains(type) {
                        ignored = Set(fields.map(\.name)).subtracting(["device", "inode", "birth", "kind"])
                        if kind == S_IFREG { ignored.subtract(["size", "modified", "modified ns"]) }
                    } else {
                        if type == "exfat" || type == "msdos", kind == S_IFREG, size == 0 { ignored.insert("inode") }
                        if allowed == "link", kind != S_IFDIR { ignored.formUnion(["links", "changed"]) }
                        if allowed == "emptied", kind == S_IFDIR {
                            ignored.formUnion(["links", "changed", "size", "modified", "modified ns"])
                        }
                        if allowed == "moved" { ignored.insert("changed") }
                    }
                    var info = stat()
                    (info.st_dev, info.st_ino, info.st_nlink, info.st_mode, info.st_size) = (3, 4, 2, kind | 0o644, off_t(size))
                    let state = VerifiedTree.State(info)
                    let volume = VerifiedTree.Volume(type: type, storage: .supported)
                    func matches(_ info: stat) -> Bool {
                        state.matches(.init(info), on: volume, hasRemovedLink: allowed == "link",
                                      isEmptied: allowed == "emptied", isMoved: allowed == "moved")
                    }
                    XCTAssertTrue(matches(info))
                    for (name, change) in fields {
                        var other = info
                        change(&other)
                        XCTAssertEqual(matches(other), ignored.contains(name), "\(type) \(kind) \(size) \(allowed): \(name)")
                    }
                }
            }
        }
    }

    func testEveryChangeOfATreeIsFound() throws {
        typealias Case = (name: String, changed: String, change: (TreeMove, String) throws -> Void)
        let cases: [Case] = [
            ("contents with the same size and time", "/file", { _, item in try overwriteKeepingTime(item + "/file") }),
            ("longer", "/file", { _, item in try append("x", to: item + "/file") }),
            ("time", "/file", { _, item in setModified(URL(exactPath: item + "/file"), secondsFromNow: -100) }),
            ("mode of a file", "/file", { _, item in XCTAssertEqual(chmod(item + "/file", 0o600), 0) }),
            ("mode of a folder", "/sub", { _, item in XCTAssertEqual(chmod(item + "/sub", 0o700), 0) }),
            ("mode of the root", "", { _, item in XCTAssertEqual(chmod(item, 0o700), 0) }),
            ("flags", "/empty", { _, item in XCTAssertEqual(chflags(item + "/empty", UInt32(UF_HIDDEN)), 0) }),
            ("access list", "/empty", { _, item in setACL("allow:read", at: URL(exactPath: item + "/empty")) }),
            ("new attribute", "/sub", { _, item in XCTAssertEqual(setxattr(item + "/sub", "com.example.new", "x", 1, 0, 0), 0) }),
            ("same size of an attribute", "/file",
             { _, item in XCTAssertEqual(setxattr(item + "/file", "com.example.rc", "other", 5, 0, 0), 0) }),
            ("removed attribute", "/file", { _, item in XCTAssertEqual(removexattr(item + "/file", "com.example.rc", 0), 0) }),
            ("quarantine", "/file", { _, item in
                XCTAssertEqual(setxattr(item + "/file", "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0)
            }),
            ("new hard link", "/file", { move, item in XCTAssertEqual(link(item + "/file", move.root.path + "/hard"), 0) }),
            ("equal file", "/file", { move, item in replaceFile(at: URL(exactPath: item + "/file"), with: "contents", temporary: move.root) }),
            ("equal empty file", "/empty", { move, item in replaceFile(at: URL(exactPath: item + "/empty"), with: "", temporary: move.root) }),
            ("equal link", "/link", { _, item in
                XCTAssertEqual(unlink(item + "/link"), 0)
                XCTAssertEqual(symlink("sub", item + "/link"), 0)
            }),
            ("folder instead of a link", "/link", { _, item in
                XCTAssertEqual(unlink(item + "/link"), 0)
                XCTAssertEqual(mkdir(item + "/link", 0o755), 0)
            }),
            ("link to a moved folder", "/sub", { move, item in
                XCTAssertEqual(rename(item + "/sub", move.root.path + "/sub"), 0)
                XCTAssertEqual(symlink(move.root.path + "/sub", item + "/sub"), 0)
            }),
            ("pipe instead of a file", "/file", { _, item in
                XCTAssertEqual(unlink(item + "/file"), 0)
                XCTAssertEqual(mkfifo(item + "/file", 0o600), 0)
            }),
            ("added file", "/sub/a", { _, item in try put(item + "/sub/a", "foreign") }),
            ("added ._ file", "/._file", { _, item in try put(item + "/._file", "foreign") }),
            ("added folder", "/ž", { _, item in XCTAssertEqual(mkdir(item + "/ž", 0o755), 0) }),
            ("removed file", "/sub/child", { _, item in XCTAssertEqual(unlink(item + "/sub/child"), 0) }),
            ("renamed file", "/file", { _, item in XCTAssertEqual(rename(item + "/file", item + "/file2"), 0) }),
            ("one added and one removed", "/sub/child", { _, item in
                XCTAssertEqual(rename(item + "/sub/child", item + "/sub/b"), 0)
            }),
            ("equal root", "/empty", { _, item in
                XCTAssertEqual(rename(item, item + "-"), 0)
                try makeSmallTree(at: item)
            }),
            ("missing root", "", { _, item in XCTAssertEqual(rename(item, item + "-"), 0) })
        ]
        for (name, changed, change) in cases {
            let move = try fixture()
            try makeSmallTree(at: move.item)
            let tree = try move.list()
            try tree.requireUnchanged(requiresRemoval: true)
            try change(move, move.item)
            let before = try treeState(move.source.url.path), error = thrown { try tree.requireUnchanged() }
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: move.item + changed))), name)
            XCTAssertEqual(try treeState(move.source.url.path), before, name)
        }
        // Another folder at the path of the open parent
        let move = try fixture(), folder = move.source.url.path
        try makeSmallTree(at: move.item)
        let tree = try move.list()
        XCTAssertEqual(rename(folder, folder + "-"), 0)
        XCTAssertEqual(mkdir(folder, 0o755), 0)
        XCTAssertEqual(text(thrown { try tree.requireUnchanged() }),
                       text(FileManagerError.itemChangedSinceOperation(move.source.url)))
    }

    /// After a rename, only the time of the last change of the root may be different.
    func testMovedTreeKeepsItsList() throws {
        for isExchanged in [true, false] {
            let move = try fixture(), moved = move.target.url.path + "/moved"
            try makeSmallTree(at: move.item)
            let tree = try move.list()
            if isExchanged { try put(moved, "other") }
            XCTAssertEqual(renameatx_np(AT_FDCWD, move.item, AT_FDCWD, moved, UInt32(isExchanged ? RENAME_SWAP : RENAME_EXCL)), 0)
            let other = tree.moved(to: "moved", in: move.target)
            XCTAssertEqual(other.path, moved)
            try other.requireUnchanged()
            XCTAssertNotNil(other.item(at: moved + "/sub/child"))
            XCTAssertEqual(chmod(moved, 0o700), 0)
            XCTAssertEqual(text(thrown { try other.requireUnchanged() }),
                           text(FileManagerError.itemChangedSinceOperation(URL(exactPath: moved))))
            XCTAssertEqual(chmod(moved, 0o755), 0)
            try other.requireUnchanged()
            XCTAssertEqual(chmod(moved + "/sub", 0o755), 0)
            XCTAssertEqual(text(thrown { try other.requireUnchanged() }),
                           text(FileManagerError.itemChangedSinceOperation(URL(exactPath: moved + "/sub"))))
        }
    }

    // MARK: "._" files

    /// On a volume without its own attributes, only an AppleDouble file of an existing item is skipped.
    func testOnlyRealAttributeFilesAreSkipped() throws {
        for (name, contents, isSkipped) in [("._file", appleDouble, true), ("._sub", appleDouble, true), ("._file", "ordinary", false),
                                            ("._._file", appleDouble, false)] {
            for folder in ["", "/sub"] {
                let move = try fixture(), description = "\(folder)/\(escaped(name)) \(contents == appleDouble)"
                try makeSmallTree(at: move.item)
                try put(move.item + "/sub/file", "file")
                if name == "._sub" { XCTAssertEqual(mkdir(move.item + "/sub/sub", 0o755), 0) }
                if name == "._._file" { try put(move.item + folder + "/._file", appleDouble) }
                let path = move.item + folder + "/" + name
                try put(path, contents)
                let before = try treeState(move.source.url.path)
                var tree: VerifiedTree?
                let error = thrown { tree = try VerifiedTree("item", in: move.source, on: fat) }
                XCTAssertEqual(text(error), isSkipped ? "no error" : text(FileManagerError.unsupportedItem(URL(exactPath: path))),
                               description)
                if let tree {
                    XCTAssertNil(tree.item(at: path), description)
                    try tree.requireUnchanged()
                    _ = try move.copy(tree, on: fat)
                    XCTAssertEqual(try listedNames(atPath: move.copy + folder).filter { $0.hasPrefix("._") }, [], description)
                    XCTAssertTrue(move.discardCopy(), description)
                }
                XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
                if tree == nil { XCTAssertEqual(try treeState(move.source.url.path), before, description) }
            }
        }
        // Without its owner, it is never an attribute file. No such file is created here.
        let move = try fixture()
        for name in ["._other", "._", "._\u{301}", "._._item"] {
            XCTAssertTrue(VerifiedTree.isReserved(name))
            XCTAssertFalse(try VerifiedTree.isAttributeFile(name, in: move.source.descriptor, at: move.root), escaped(name))
        }
        // Beside the root, and the root itself
        try put(move.item, "contents")
        try put(move.source.url.path + "/._item", "ordinary")
        XCTAssertEqual(text(thrown { _ = try VerifiedTree("item", in: move.source, on: fat) }),
                       text(FileManagerError.unsupportedItem(URL(exactPath: move.source.url.path + "/._item"))))
        XCTAssertNoThrow(try move.list())
        try put(move.source.url.path + "/other", "contents")
        try put(move.source.url.path + "/._other", appleDouble)
        XCTAssertEqual(text(thrown { _ = try VerifiedTree("._other", in: move.source, on: fat) }),
                       text(FileManagerError.unsupportedItem(URL(exactPath: move.source.url.path + "/._other"))))
    }

    /// The target could replace such a file with the attributes of another one.
    func testReservedNamesAreRefusedOnlyWhereTheTargetUsesThem() throws {
        let noAttributes = VerifiedTree.Volume(type: "other", storage: .unknown)
        for (name, contents) in [("._a", "ordinary"), ("._a", appleDouble), ("._\u{301}x", "ordinary")] {
            for isRoot in [true, false] {
                let move = try fixture(), description = "\(escaped(name)) \(isRoot)"
                let root = isRoot ? name : "item", path = move.source.url.path + "/" + (isRoot ? name : "item/sub/" + name)
                if !isRoot { try makeSmallTree(at: move.item) }
                try put(path, contents)
                let folder = isRoot ? move.source.url.path : move.item + "/sub"
                try put(folder + "/" + String(name.unicodeScalars.dropFirst(2)), "owner")
                let before = try treeState(move.source.url.path), tree = try move.list(root)
                for volume in [fat, noAttributes] {
                    XCTAssertEqual(text(thrown { _ = try move.copy(tree, on: volume) }),
                                   text(FileManagerError.unsupportedItem(URL(exactPath: path))), description)
                    XCTAssertEqual(move.created.count, 0, description)
                    XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
                }
                _ = try move.copy(tree)
                XCTAssertEqual(try treeState(move.target.url.path + "/" + root, .copied),
                               try treeState(move.source.url.path + "/" + root, .copied), description)
                XCTAssertEqual(try treeState(move.source.url.path), before, description)
            }
        }
        // An ordinary "._item" is already in the target.
        for kind in ["file", "folder", "link"] {
            let move = try fixture()
            if kind == "file" { try put(move.item, "contents") }
            if kind == "folder" { try makeSmallTree(at: move.item) }
            if kind == "link" { XCTAssertEqual(symlink("missing", move.item), 0) }
            let foreign = move.target.url.path + "/._item"
            try put(foreign, "foreign")
            let before = try treeState(move.root.path), tree = try move.list()
            XCTAssertEqual(text(thrown { _ = try move.copy(tree, on: fat) }),
                           text(FileManagerError.destinationExists(URL(exactPath: foreign))), kind)
            XCTAssertEqual(move.created.count, 0, kind)
            XCTAssertEqual(try treeState(move.root.path), before, kind)
            _ = try move.copy(tree)
        }
    }

    /// F5 skips an AppleDouble file that already exists in the copy. A move would then remove its only copy.
    func testCollisionOfAnAttributeFileIsNeverSkipped() throws {
        let move = try fixture()
        XCTAssertEqual(mkdir(move.item, 0o755), 0)
        for number in 1...6 {
            try put(move.item + "/\(number)", "contents")
            try put(move.item + "/._\(number)", appleDouble + "\(number)")
        }
        let tree = try move.list(), before = try treeState(move.source.url.path), once = OnceFlag(), copy = move.copy
        let error = thrown {
            _ = try move.copy(tree) { _ in
                guard once.claim() else { return }
                // Those that were not copied yet are taken by another app.
                for number in 1...6 { try? put(copy + "/._\(number)", "foreign", mayExist: true) }
            }
        }
        let foreign = try listedNames(atPath: copy).filter { (try? Data(contentsOf: URL(exactPath: copy + "/" + $0))) == Data("foreign".utf8) }
        XCTAssertFalse(foreign.isEmpty)
        XCTAssertTrue(foreign.contains { text(error) == text(FileManagerError.destinationExists(URL(exactPath: copy + "/" + $0))) },
                      "\(foreign): \(text(error))")
        XCTAssertFalse(move.discardCopy())
        XCTAssertEqual(try listedNames(atPath: copy), foreign)
        XCTAssertEqual(try treeState(move.source.url.path), before)
    }

    // MARK: Complete copies

    func testCopyKeepsEverythingAndIsNeverAClone() throws {
        let mebibyte = 1_024 * 1_024
        let cases: [(name: String, create: (String) throws -> Void)] = [
            ("file", { try put($0, "contents") }),
            ("empty file", { try put($0, "") }),
            ("only a resource fork", { path in
                try put(path, "")
                let fork = [UInt8](repeating: 0x52, count: 5_000)
                XCTAssertEqual(setxattr(path, XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0), 0)
            }),
            ("sparse", { try makeSparseFile(URL(exactPath: $0), holes: [(mebibyte, 2 * mebibyte)]) }),
            ("compressed", { try makeCompressedFile($0) }),
            ("broken link", { XCTAssertEqual(symlink("missing/ž", $0), 0) }),
            ("link to a folder", { XCTAssertEqual(symlink(".", $0), 0) }),
            ("link with attributes", { path in
                XCTAssertEqual(symlink("missing", path), 0)
                XCTAssertEqual(setxattr(path, "com.example.rc", "value", 5, 0, XATTR_NOFOLLOW), 0)
                XCTAssertEqual(lchmod(path, 0o700), 0)
                XCTAssertEqual(lchflags(path, UInt32(UF_HIDDEN)), 0)
                setModified(URL(exactPath: path), secondsFromNow: -5_000)
            }),
            ("empty folder", { XCTAssertEqual(mkdir($0, 0o755), 0) }),
            ("empty 0555 folder", { XCTAssertEqual(mkdir($0, 0o555), 0) }),
            ("flags", { path in
                try put(path, "contents")
                XCTAssertEqual(chflags(path, UInt32(UF_HIDDEN | UF_NODUMP | UF_TRACKED)), 0)
            }),
            ("tree", { try makeMovableTree(at: $0) })
        ]
        for (name, create) in cases {
            for rootName in name == "tree" || name == "sparse" ? ["item"] : ["item"] + exactNames {
                let move = try fixture(), description = "\(name) \(escaped(rootName))"
                let path = move.source.url.path + "/" + rootName, copyPath = move.target.url.path + "/" + rootName
                try create(path)
                // Otherwise it could be too new to be cloned.
                if name == "file" { makeOld(URL(exactPath: path)) }
                let before = try treeState(move.source.url.path), tree = try move.list(rootName)
                let reports = ReportLog()
                let copy = try move.copy(tree, progress: { reports.add($0) })
                XCTAssertEqual(try treeState(copyPath, .copied), try treeState(path, .copied), description)
                XCTAssertEqual(try listedNames(atPath: move.target.url.path).map { Array($0.utf8) }, [Array(rootName.utf8)], description)
                XCTAssertEqual(try treeState(move.source.url.path), before, description)
                XCTAssertEqual(move.created.count, try treeState(path).count, description)
                XCTAssertEqual(copy.size, tree.size, description)
                let bytes = reports.values.compactMap(\.completedBytes)
                XCTAssertEqual(bytes, bytes.sorted(), description)
                // The system copies a compressed file without any progress, so the whole size is reported after it.
                XCTAssertEqual(bytes.last ?? 0, tree.size, description)
                XCTAssertTrue(reports.values.allSatisfy { $0.totalBytes == tree.size && $0.completed == 0 }, description)
                if name == "sparse" {
                    XCTAssertLessThan(try allocatedBytes(URL(exactPath: copyPath)), 3 * mebibyte)
                }
                if name == "compressed" {
                    // `treeState` compares the contents. Whether the copy is compressed is up to the system.
                    XCTAssertNotEqual(try status(path).st_flags & UInt32(UF_COMPRESSED), 0)
                }
                if name == "tree" {
                    // Hard links become separate files.
                    XCTAssertEqual(try status(path + "/hard 1").st_ino, try status(path + "/hard 2").st_ino)
                    XCTAssertNotEqual(try status(copyPath + "/hard 1").st_ino, try status(copyPath + "/hard 2").st_ino)
                }
                // Everything still matches later, and both can be removed completely.
                for tree in [tree, copy] { for _ in 0..<2 { try tree.requireUnchanged(requiresRemoval: true) } }
                try flushAndRemove([tree], [copy], move, description)
            }
        }
    }

    /// The same scenario runs on all disk images.
    func testMovedTreeLeavesNothing() throws {
        for isFAT in [false, true] {
            let move = try fixture()
            for (from, to) in [(move.source.url, move.target.url), (move.target.url, move.source.url)] {
                // Only the items are those that exFAT and FAT can have. Both folders are on the local volume.
                try verifyMovedTree(from: from, to: to, isFAT: isFAT, isCompressed: true, isTracked: !isFAT, "FAT \(isFAT)")
            }
        }
    }

    func testNamesInAFolderKeepTheirExactBytes() throws {
        for contents in ["contents", ""] {
            let move = try fixture()
            for folder in [""] + exactNames.map({ "/" + $0 }) {
                XCTAssertEqual(mkdir(move.item + folder, 0o755), 0)
                for name in exactNames {
                    try put(move.item + folder + "/file " + name, contents)
                    if !folder.isEmpty { try put(move.item + folder + "/" + name, contents) }
                    XCTAssertEqual(symlink(name, move.item + folder + "/link" + name), 0)
                }
            }
            let tree = try move.list(), copy = try move.copy(tree), state = try treeState(move.copy, .copied)
            XCTAssertEqual(state, try treeState(move.item, .copied))
            XCTAssertEqual(state.count, 1 + 8 + 4 * (1 + 12))
            try flushAndRemove([tree], [copy], move, contents)
        }
    }

    /// `copyfile` changes the value. A read-only copy gets the exact one too, and keeps its mode.
    func testExactQuarantineAndModeAreKept() throws {
        var refused = 0
        for value in [quarantine, nil] {
            for mode in [0o644, 0o444, 0o400, 0o755, 0o555, 0o500] as [mode_t] {
                for kind in ["file", "empty file", "folder", "nested folder", "nested file"] {
                    let move = try fixture(), description = "\(kind) \(String(mode, radix: 8)) \(value ?? "none")"
                    let marked = kind.hasPrefix("nested") ? move.item + "/nested" : move.item
                    if kind.hasPrefix("nested") { XCTAssertEqual(mkdir(move.item, 0o755), 0) }
                    if kind.hasSuffix("folder") { XCTAssertEqual(mkdir(marked, 0o755), 0) }
                    else { try put(marked, kind == "empty file" ? "" : "contents") }
                    if let value {
                        XCTAssertEqual(setxattr(marked, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
                    }
                    XCTAssertEqual(chmod(marked, mode), 0)
                    let before = try treeState(move.source.url.path)
                    if kind.hasSuffix("folder"), mode & 0o100 == 0 {
                        // A folder that cannot be searched cannot be listed safely, not even an empty one.
                        refused += 1
                        XCTAssertEqual(text(thrown { _ = try move.list() }),
                                       text(FileManagerError.readFailed(URL(exactPath: marked), EACCES)), description)
                        XCTAssertEqual(move.created.count, 0, description)
                        XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
                        XCTAssertEqual(try treeState(move.source.url.path), before, description)
                    } else {
                        let copy = try move.copy(try move.list())
                        let copied = move.copy + marked.dropFirst(move.item.utf8.count)
                        XCTAssertEqual(attributes(copied)["com.apple.quarantine"], value.map { Data($0.utf8) }, description)
                        XCTAssertEqual(try status(copied).st_mode & 0o7777, mode, description)
                        XCTAssertEqual(try treeState(move.copy, .copied), try treeState(move.item, .copied), description)
                        XCTAssertEqual(try treeState(move.source.url.path), before, description)
                        try copy.requireUnchanged(requiresRemoval: true)
                    }
                }
            }
        }
        XCTAssertEqual(refused, 12)
    }

    func testLostQuarantineIsAnError() throws {
        // A quarantine that cannot be stored or written. The mode must be back even then.
        for (code, storage, error) in [(ENOTSUP, FileQuarantine.Storage.unknown, ENOTSUP), (EIO, .supported, EIO)] {
            let move = try fixture()
            try put(move.item, "contents")
            XCTAssertEqual(chmod(move.item, 0o444), 0)
            let file = FileExchange.OpenFile(open(move.item, O_RDONLY | O_NOFOLLOW))
            let value = FileQuarantine(value: Data(quarantine.utf8), calls: .init(write: { _, _ in code }, storage: { _ in storage }))
            XCTAssertEqual(thrown { try FileOperationEngine.setQuarantine(value, of: file.descriptor, at: URL(exactPath: move.item)) }
                as? FileQuarantineError, .failed(path: move.item, code: error))
            XCTAssertEqual(try status(move.item).st_mode & 0o7777, 0o444)
            XCTAssertNil(attributes(move.item)["com.apple.quarantine"])
        }
        // `copyfile` changes the value of a link too, so its exact value is set again.
        for isNested in [false, true] {
            let move = try fixture(), path = move.item + (isNested ? "/link" : "")
            if isNested { XCTAssertEqual(mkdir(move.item, 0o755), 0) }
            XCTAssertEqual(symlink("missing", path), 0)
            XCTAssertEqual(setxattr(path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, XATTR_NOFOLLOW), 0)
            let before = try treeState(move.source.url.path)
            var copy: VerifiedTree?
            XCTAssertEqual(text(thrown { copy = try move.copy(try move.list()) }), "no error", "nested \(isNested)")
            if let copy {
                XCTAssertEqual(attributes(move.copy + (isNested ? "/link" : ""))["com.apple.quarantine"], Data(quarantine.utf8))
                XCTAssertEqual(try treeState(move.copy, .copied), try treeState(move.item, .copied))
                XCTAssertNoThrow(try copy.requireUnchanged(requiresRemoval: true))
            }
            XCTAssertTrue(move.discardCopy())
            XCTAssertEqual(try listedNames(atPath: move.target.url.path), [])
            XCTAssertEqual(try treeState(move.source.url.path), before)
        }
        // A copy must not have one that its source does not have.
        let move = try fixture()
        try put(move.item, "contents")
        let source = try move.list()
        _ = try move.copy(source)
        XCTAssertEqual(setxattr(move.copy, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0)
        let copy = try move.listCopy(of: source)
        XCTAssertEqual(thrown { try source.requireComplete(copy) } as? FileQuarantineError, .different(path: move.copy))
    }

    /// APFS and HFS+ have to keep all of this. The same difference is allowed on any other volume.
    func testLostMetadataIsAnErrorOnlyOnAPFSAndHFS() throws {
        let cases: [(name: String, isAlwaysRequired: Bool, change: (String) throws -> Void)] = [
            ("access list", false, { setACL("allow:read", at: URL(exactPath: $0)) }),
            ("permissions", false, { XCTAssertEqual(chmod($0, 0o600), 0) }),
            ("hidden", false, { XCTAssertEqual(chflags($0, UInt32(UF_HIDDEN)), 0) }),
            ("nodump", false, { XCTAssertEqual(chflags($0, UInt32(UF_NODUMP)), 0) }),
            ("time", false, { setModified(URL(exactPath: $0), secondsFromNow: -3_000) }),
            ("attribute", true, { XCTAssertEqual(setxattr($0, "com.example.new", "x", 1, 0, 0), 0) }),
            ("size of an attribute", true, { XCTAssertEqual(setxattr($0, "com.example.rc", "longer", 6, 0, 0), 0) }),
            ("removed attribute", true, { XCTAssertEqual(removexattr($0, "com.example.rc", 0), 0) })
        ]
        for (name, isAlwaysRequired, change) in cases {
            for (sourceType, copyType) in [("apfs", "apfs"), ("exfat", "hfs"), ("smbfs", "apfs"), ("apfs", "msdos"), ("hfs", "smbfs")] {
                let move = try fixture(), description = "\(name) \(sourceType) \(copyType)"
                try put(move.item, "contents")
                XCTAssertEqual(setxattr(move.item, "com.example.rc", "value", 5, 0, 0), 0)
                // Only these types decide. An access list is read only on a volume that can keep it.
                let sourceVolume = VerifiedTree.Volume(type: sourceType, storage: .supported)
                let copyVolume = VerifiedTree.Volume(type: copyType, storage: .supported)
                let source = try VerifiedTree("item", in: move.source, on: sourceVolume)
                XCTAssertNoThrow(try source.requireComplete(try move.copy(source, on: copyVolume)), description)
                try change(move.copy)
                let copy = try VerifiedTree("item", in: move.target, on: copyVolume, like: source)
                let isRequired = isAlwaysRequired || ["apfs/apfs", "exfat/hfs"].contains(sourceType + "/" + copyType)
                XCTAssertEqual(text(thrown { try source.requireComplete(copy) }), isRequired
                    ? text(FileManagerError.copyFailed(URL(exactPath: move.item), ENOTSUP)) : "no error", description)
            }
        }
    }

    /// A copy keeps the own entries of the source in their exact order. The target folder decides
    /// about the inherited ones, so a copy leaves out those of the source.
    func testOnlyOwnAccessEntriesAreCompared() throws {
        let inherited = "allow,file_inherit,directory_inherit:read"
        func create(_ kind: String, at item: String) throws -> String {
            if kind != "file" { XCTAssertEqual(mkdir(item, 0o755), 0) }
            let path = item + (kind == "nested file" ? "/child" : "")
            if kind != "folder" { try put(path, "contents") }
            return path
        }
        for kind in ["file", "folder", "nested file"] {
            for (sourceFolder, targetFolder) in [(nil, inherited), (inherited, nil), (inherited, inherited)] as [(String?, String?)] {
                for hasOwn in [false, true] {
                    let move = try fixture()
                    let description = "\(kind), inherited by the source \(sourceFolder != nil), "
                        + "by the copy \(targetFolder != nil), own \(hasOwn)"
                    setACL(sourceFolder, at: move.source.url)
                    setACL(targetFolder, at: move.target.url)
                    let path = try create(kind, at: move.item)
                    if hasOwn { for item in Set([move.item, path]) { addOwnAccess(to: item, description) } }
                    let tree = try move.list(), before = try treeState(move.source.url.path)
                    let expected = try treeState(move.item, .copied, accessLists: copiedAccessLists(
                        of: move.item, inheriting: targetFolder == nil ? nil : "read"))
                    var copy: VerifiedTree?
                    XCTAssertEqual(text(thrown { copy = try move.copy(tree) }), "no error", description)
                    if let copy {
                        XCTAssertEqual(try treeState(move.copy, .copied), expected, description)
                        XCTAssertNoThrow(try copy.requireUnchanged(), description)
                    }
                    XCTAssertEqual(try treeState(move.source.url.path), before, description)
                    XCTAssertTrue(move.discardCopy(), description)
                    XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
                }
            }
            for (name, own) in [("same", ownAccess), ("missing", [ownAccess[0], ownAccess[2]]),
                                ("added", ownAccess + [everyone + "allow:readattr"]),
                                ("swapped", [ownAccess[1], ownAccess[0], ownAccess[2]]),
                                ("denied", [ownAccess[0], everyone + "deny:chown", ownAccess[2]]),
                                ("other rights", [ownAccess[0], ownAccess[1], everyone + "allow:readattr,readextattr"])]
                + (kind == "folder" ? [("inherited by others", [ownAccess[0], everyone + "allow,file_inherit:chown", ownAccess[2]])] : []) {
                let move = try fixture(), description = "\(kind), \(name)"
                setACL(inherited, at: move.source.url)
                setACL("allow,file_inherit,directory_inherit:readsecurity", at: move.target.url)
                let path = try create(kind, at: move.item), copied = move.copy + path.dropFirst(move.item.utf8.count)
                addOwnAccess(to: path, description)
                let source = try move.list()
                try move.copyWithoutVerifying(source)
                let entries = accessEntries(copied)
                setAccessEntries(own + entries.filter(isInherited), of: copied)
                XCTAssertEqual(accessEntries(copied) == entries, name == "same", "\(description): \(entries)")
                let copy = try move.listCopy(of: source)
                XCTAssertEqual(text(thrown { try source.requireComplete(copy) }), name == "same" ? "no error"
                    : text(FileManagerError.copyFailed(URL(exactPath: path), ENOTSUP)), description)
            }
        }
        // Names and numbers can be missing, and only a complete entry can be inherited.
        for (text, expected, isInherited) in [
            ("user:U:name:501:allow:read", ["U", "allow", "read"], false), ("user:U:::allow:read", ["U", "allow", "read"], false),
            ("group:U:::deny,inherited,file_inherit:read,write", ["U", "deny,inherited,file_inherit", "read,write"], true),
            ("user:U:name:501:allow,inherited:", ["U", "allow,inherited", ""], true),
            ("user::::allow,inherited:read", ["", "allow,inherited", "read"], true),
            ("U:::inherited:", ["", "inherited", ""], true), ("user:U:name:501:allow,file_inherit:read", ["U", "allow,file_inherit", "read"], false),
            ("user:U:allow,inherited:read", ["user:U:allow,inherited:read"], false), ("inherited", ["inherited"], false),
            ("", [""], false), ("!#acl 1 defer_inherit", ["!#acl 1 defer_inherit"], false), ("!#acl 2", ["!#acl 2"], false)
        ] {
            for before in [[], ["user:A:a:1:allow:read"]] {
                let lines = VerifiedTree.accessEntries((["!#acl 1"] + before + [text]).map { $0 + "\n" }.joined())
                XCTAssertEqual(lines, before.map { _ in ["A", "allow", "read"] } + [expected], text)
            }
            XCTAssertEqual(VerifiedTree.isInherited(expected), isInherited, text)
        }
        XCTAssertEqual(VerifiedTree.accessEntries("!#acl 1 defer_inherit\nuser:U:::allow:read\n"),
                       [["!#acl 1 defer_inherit"], ["U", "allow", "read"]])
        XCTAssertEqual(VerifiedTree.accessEntries("!#acl 1\n"), [])
        XCTAssertEqual(VerifiedTree.accessEntries("!#acl 1\n\nuser:U:::allow:read"), [[""], ["U", "allow", "read"]])
        // Two lists of the same item also compare the inherited entries.
        let move = try fixture()
        setACL(inherited, at: move.source.url)
        try put(move.item, "contents")
        let first = try move.list()
        setAccessEntries([everyone + "allow,inherited:readattr"], of: move.item)
        let second = try move.list()
        XCTAssertNotEqual(first.root.details, second.root.details)
        XCTAssertEqual(text(thrown { try first.requireUnchanged() }),
                       text(FileManagerError.itemChangedSinceOperation(URL(exactPath: move.item))))
    }

    /// The complete rule: only "invisible" may move between the bit and UF_HIDDEN.
    func testOnlyTheInvisibleBitMayMoveFromOrToTheFinderInfo() {
        let hidden = UInt32(UF_HIDDEN), zeros = Data(count: 32)
        func info(_ bytes: [Int: UInt8], count: Int = 32) -> Data { Data((0..<count).map { bytes[$0] ?? 0 }) }
        func keeps(_ source: Data?, _ copy: Data?, _ sourceFlags: UInt32 = 0, _ copyFlags: UInt32 = 0) -> Bool {
            VerifiedTree.keepsFinderInfo((source, sourceFlags), in: (copy, copyFlags))
        }
        // The bit and the flag of the source, then of the copy, as four binary digits
        let allowed = Array("TTFFTTTTFTTTFTTT")
        for rest in [[:], [0: 0x54, 9: 0x0c], [8: 0x04]] as [[Int: UInt8]] {
            let plain = info(rest), withBit = info(rest.merging([8: 0x40]) { $0 | $1 })
            for number in 0..<16 {
                for sourceNone in [plain] + (rest.isEmpty ? [nil] : []) {
                    for copyNone in [plain] + (rest.isEmpty ? [nil] : []) {
                        // Any other flag, such as the one for backups, changes nothing.
                        for flags in [0, UInt32(UF_NODUMP)] {
                            XCTAssertEqual(keeps(number & 8 != 0 ? withBit : sourceNone, number & 2 != 0 ? withBit : copyNone,
                                                 flags | (number & 4 != 0 ? hidden : 0), flags | (number & 1 != 0 ? hidden : 0)),
                                           allowed[number] == "T", "\(rest) \(number)")
                        }
                    }
                }
            }
        }
        // Every other bit must be the same, with or without the invisible one.
        for index in 0..<32 {
            for bit in (0..<8).map({ UInt8(1) << $0 }) where index != 8 || bit != 0x40 {
                for invisible in [0, 0x40] as [UInt8] {
                    let plain = info([8: invisible]), changed = info([8: invisible].merging([index: bit]) { $0 | $1 })
                    XCTAssertTrue(keeps(changed, changed), "\(index) \(bit)")
                    for (source, copy) in [(plain, changed), (changed, plain)] {
                        XCTAssertFalse(keeps(source, copy, hidden, hidden), "\(index) \(bit)")
                    }
                    if invisible == 0 {
                        for (source, copy) in [(nil, changed), (changed, nil)] as [(Data?, Data?)] {
                            XCTAssertFalse(keeps(source, copy, hidden, hidden), "\(index) \(bit)")
                        }
                    }
                }
            }
        }
        XCTAssertTrue(keeps(nil, zeros) && keeps(zeros, nil) && keeps(nil, nil))
        // With another length, there is no bit, and everything must be the same.
        for count in [0, 8, 9, 16, 31, 33, 64] {
            for value in [info([:], count: count), info([8: 0x40], count: count)] {
                XCTAssertTrue(keeps(value, value), "\(count)")
                for other in [nil, zeros, info([8: 0x40]), value + [0]] as [Data?] {
                    XCTAssertFalse(keeps(value, other, hidden, hidden), "\(count)")
                    XCTAssertFalse(keeps(other, value, hidden, hidden), "\(count)")
                }
            }
        }
    }

    /// The size of a compressed file is only a number in its header, so the stored data is compared too.
    func testShorterCompressedDataIsNotACompleteCopy() throws {
        let move = try fixture()
        try makeCompressedFile(move.item)
        let source = try move.list()
        _ = try move.copy(source)
        XCTAssertEqual(unlink(move.copy), 0)
        try makeCompressedFile(move.copy, missing: 1_000)
        let copy = try move.listCopy(of: source)
        XCTAssertEqual(source.root.state.size, copy.root.state.size)
        XCTAssertEqual(text(thrown { try source.requireComplete(copy) }),
                       text(FileManagerError.copyFailed(URL(exactPath: move.item), ENOTSUP)))
    }

    /// No list is made like this today. It would hide the items that only one of the lists has.
    func testListsWithDifferentItemsAreNeverTheSame() throws {
        for changed in ["", "/sub"] {
            let move = try fixture()
            try makeSmallTree(at: move.item)
            let source = try move.list()
            _ = try move.copy(source)
            let modified = try status(move.copy + changed).st_mtimespec
            try put(move.copy + changed + "/z", "foreign")
            XCTAssertEqual(utimensat(AT_FDCWD, move.copy + changed, [modified, modified], AT_SYMLINK_NOFOLLOW), 0)
            let copy = try VerifiedTree("item", in: move.target, on: move.targetVolume)
            XCTAssertEqual(text(thrown { try source.requireComplete(copy) }),
                           text(FileManagerError.itemChangedSinceOperation(URL(exactPath: move.copy + changed))), changed)
        }
    }

    /// ditto compresses the file, and the system keeps its data in the resource fork. A separate copy
    /// shows what the system reports meanwhile. Random bytes of only 4 values keep all copies small.
    func testCopyOfALargeCompressedFile() async throws {
        let move = try fixture(), plain = move.root.path + "/plain"
        let block = 32 * 1_024, size = 16 * 1_024 * 1_024
        let output = open(plain, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        for _ in stride(from: 0, to: size, by: 2 * block) {
            let data = Data(randomData(block).map { $0 & 3 }) + Data(count: block)
            XCTAssertEqual(data.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }, 2 * block)
        }
        close(output)
        let hash = SHA256.hash(data: try Data(contentsOf: URL(exactPath: plain)))

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        // Otherwise it clones the file, which is never compressed.
        ditto.arguments = ["--noclone", "--hfsCompression", plain, move.item]
        try ditto.run()
        let deadline = Date(timeIntervalSinceNow: 20)
        while ditto.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard !ditto.isRunning else {
            kill(ditto.processIdentifier, SIGKILL)
            return XCTFail("ditto was still running after 20 s, so it was killed")
        }
        XCTAssertEqual(ditto.terminationStatus, 0)
        XCTAssertEqual(unlink(plain), 0)
        guard try status(move.item).st_flags & UInt32(UF_COMPRESSED) != 0 else {
            throw XCTSkip("UNVERIFIED: ditto did not compress the file")
        }

        let before = try treeState(move.source.url.path), tree = try move.list(), reports = ReportLog(), start = Date()
        let copy = try move.copy(tree, progress: { reports.add($0) })
        let isCompressed = try status(move.copy).st_flags & UInt32(UF_COMPRESSED) != 0
        print("VOLUMEMOVE compressed: \(storedSizes(move.item)) copied as \(storedSizes(move.copy)) "
            + "(compressed \(isCompressed)) in \(Date().timeIntervalSince(start)) s")
        for path in [move.item, move.copy] {
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: URL(exactPath: path))), hash)
        }
        XCTAssertEqual(tree.size, Int64(size))
        XCTAssertEqual(try treeState(move.copy, .copied), try treeState(move.item, .copied))
        XCTAssertEqual(try treeState(move.source.url.path), before)
        let bytes = reports.values.compactMap(\.completedBytes)
        XCTAssertEqual(bytes, bytes.sorted())
        XCTAssertEqual(bytes.last ?? 0, tree.size)

        // All attributes come before the data, so the first report about data is enough.
        let log = StepLog(), state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, _, _, _, context in
            Unmanaged<StepLog>.fromOpaque(context!).takeUnretainedValue().add("(\(what), \(stage))", "")
            return what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(log).toOpaque())
        let source = open(move.item, O_RDONLY | O_NOFOLLOW)
        let measured = open(move.root.path + "/measured", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        let result = fcopyfile(source, measured, state, copyfile_flags_t(COPYFILE_ALL))
        XCTAssertEqual(result, log.steps.contains("(\(COPYFILE_COPY_DATA), \(COPYFILE_PROGRESS))") ? -1 : 0, "\(errno)")
        close(source)
        close(measured)
        let counts = Dictionary(log.steps.map { ($0, 1) }, uniquingKeysWith: +)
        print("VOLUMEMOVE compressed (what, stage): \(counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)x" }), "
            + "wanted (\(COPYFILE_COPY_XATTR), \(COPYFILE_PROGRESS))")
        try flushAndRemove([tree], [copy], move, "compressed")
    }

    /// The new item exists, but it cannot be opened, so nothing proves that it is ours. It is never
    /// removed, so it must be reported. Only the inherited access list of a new item refuses opening.
    func testNewItemThatCannotBeOpenedIsReported() throws {
        var unverified: [String] = []
        for (kind, entry) in [("link", "deny,file_inherit,only_inherit:read"), ("folder", "deny,directory_inherit,only_inherit:read")] {
            let move = try fixture(), probe = move.target.url.path + "/probe"
            if kind == "link" { XCTAssertEqual(symlink("missing", move.item), 0) } else { XCTAssertEqual(mkdir(move.item, 0o755), 0) }
            let tree = try move.list(), before = try treeState(move.source.url.path)
            setACL(entry, at: move.target.url)
            // Does the system really refuse opening such a new item?
            XCTAssertEqual(kind == "link" ? symlink("missing", probe) : mkdir(probe, 0o755), 0, kind)
            let opened = open(probe, O_RDONLY | (kind == "link" ? O_SYMLINK : O_DIRECTORY))
            let code = opened < 0 ? errno : 0
            if opened >= 0 { close(opened) }
            // The same list also refuses listing this folder.
            if kind == "folder" { setACL(nil, at: URL(exactPath: probe)) }
            XCTAssertEqual(kind == "link" ? unlink(probe) : removeEmptyFolder(probe), 0, kind)

            // If the system tried it again forever, this would let it continue.
            let isLate = OnceFlag(), copied = URL(exactPath: move.copy)
            let limit = DispatchWorkItem { if isLate.claim() { setACL(nil, at: copied) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: limit)
            let error = thrown { _ = try move.copy(tree) }, isLeft = (try? status(move.copy)) != nil
            limit.cancel()
            XCTAssertTrue(isLate.claim(), "\(kind): the copy did not end in 5 s")
            print("VOLUMEMOVE new \(kind): probe \(code), left \(isLeft), created \(move.created.count), \(text(error))")
            setACL(nil, at: move.target.url)
            XCTAssertEqual(try treeState(move.source.url.path), before, kind)
            guard code == EACCES, isLeft, move.created.isEmpty else {
                unverified.append(kind)
                XCTAssertEqual(isLeft, !move.created.isEmpty, "\(kind): \(text(error))")
                continue
            }
            let failure = error as? LocalCopyExecutionFailure, place = [URL(exactPath: move.copy).standardizedFileURL]
            XCTAssertEqual(failure?.disposition, .partialUncertain, "\(kind): \(text(error))")
            XCTAssertEqual(failure?.affectedPaths, place, kind)
            XCTAssertEqual(failure?.uncertainPaths, place, kind)
            let cause = kind == "link" ? FileManagerError.readFailed(URL(exactPath: move.copy), EACCES)
                : FileManagerError.writeFailed(URL(exactPath: move.copy), EACCES)
            XCTAssertEqual(failure?.message, cause.localizedDescription, kind)
            XCTAssertEqual(try listedNames(atPath: move.target.url.path), ["item"], kind)
        }
        if !unverified.isEmpty { throw XCTSkip("UNVERIFIED: no new item was left without its record: \(unverified)") }
    }

    /// Without room, nothing is created. Holes count too, because they may have to be written.
    func testMissingSpaceCreatesNothing() throws {
        // More than any disk of this Mac has.
        let size = off_t(1) << 50
        for isNested in [false, true] {
            let move = try fixture(), file = move.item + (isNested ? "/file" : "")
            if isNested { XCTAssertEqual(mkdir(move.item, 0o755), 0) }
            for path in [file] + (isNested ? [file + "2"] : []) {
                try put(path, "")
                XCTAssertEqual(truncate(path, size), 0, "\(errno)")
            }
            let tree = try move.list(), before = try status(file)
            XCTAssertEqual(tree.size, isNested ? 2 * size : size)
            XCTAssertEqual(text(thrown { _ = try move.copy(tree) }),
                           text(FileManagerError.writeFailed(URL(exactPath: move.copy), ENOSPC)))
            XCTAssertEqual(move.created.count, 0)
            XCTAssertEqual(try listedNames(atPath: move.target.url.path), [])
            XCTAssertEqual(VerifiedTree.State(try status(file)), VerifiedTree.State(before))
        }
        let move = try fixture()
        XCTAssertNoThrow(try FileOperationEngine.requireSpace(0, in: move.target, for: move.root))
        XCTAssertEqual(text(thrown { try FileOperationEngine.requireSpace(.max, in: move.target, for: move.root) }),
                       text(FileManagerError.writeFailed(move.root, ENOSPC)))
    }

    func testOccupiedDestinationStays() throws {
        for kind in ["file", "folder", "link"] {
            for foreign in ["file", "folder", "full folder", "broken link"] {
                let move = try fixture(), description = "\(kind) over \(foreign)"
                if kind == "file" { try put(move.item, "contents") }
                if kind == "folder" { try makeSmallTree(at: move.item) }
                if kind == "link" { XCTAssertEqual(symlink("missing", move.item), 0) }
                let tree = try move.list()
                if foreign == "file" { try put(move.copy, "foreign") }
                if foreign.hasSuffix("folder") { XCTAssertEqual(mkdir(move.copy, 0o755), 0) }
                if foreign == "full folder" { try put(move.copy + "/foreign", "foreign") }
                if foreign == "broken link" { XCTAssertEqual(symlink("missing", move.copy), 0) }
                let before = try treeState(move.root.path)
                XCTAssertEqual(text(thrown { _ = try move.copy(tree) }),
                               text(FileManagerError.destinationExists(URL(exactPath: move.copy))), description)
                XCTAssertEqual(move.created.count, 0, description)
                XCTAssertTrue(move.discardCopy(), description)
                XCTAssertEqual(try treeState(move.root.path), before, description)
            }
        }
    }

    // MARK: Changes during a copy

    /// Between the list and opening, while a file is read, and after it was read
    func testChangedSourceIsNeverACompleteCopy() throws {
        typealias Case = (name: String, change: @Sendable (_ root: String, _ item: String) throws -> Void)
        let before: [Case] = [
            ("same size and time", { _, item in try overwriteKeepingTime(item + "/file") }),
            ("equal file", { root, item in replaceFile(at: URL(exactPath: item + "/file"), with: "contents", temporary: URL(exactPath: root)) }),
            ("pipe", { _, item in
                XCTAssertEqual(unlink(item + "/file"), 0)
                XCTAssertEqual(mkfifo(item + "/file", 0o600), 0)
            }),
            ("link to the same file", { root, item in
                XCTAssertEqual(rename(item + "/file", root + "/moved"), 0)
                XCTAssertEqual(symlink(root + "/moved", item + "/file"), 0)
            }),
            ("folder instead of a file", { _, item in
                XCTAssertEqual(unlink(item + "/file"), 0)
                XCTAssertEqual(mkdir(item + "/file", 0o755), 0)
            }),
            ("file instead of a folder", { root, item in
                XCTAssertEqual(rename(item + "/sub", root + "/sub"), 0)
                try put(item + "/sub", "foreign")
            }),
            ("equal link", { _, item in
                XCTAssertEqual(unlink(item + "/link"), 0)
                XCTAssertEqual(symlink("sub", item + "/link"), 0)
            }),
            ("other folder", { root, item in
                XCTAssertEqual(rename(item + "/sub", root + "/sub"), 0)
                XCTAssertEqual(mkdir(item + "/sub", 0o755), 0)
                XCTAssertEqual(link(root + "/sub/child", item + "/sub/child"), 0)
            }),
            ("attribute", { _, item in XCTAssertEqual(setxattr(item + "/empty", "com.example.new", "x", 1, 0, 0), 0) }),
            ("attribute of a folder", { _, item in XCTAssertEqual(setxattr(item + "/sub", "com.example.new", "x", 1, 0, 0), 0) }),
            ("added file", { _, item in try put(item + "/sub/new", "foreign") }),
            ("added folder", { _, item in XCTAssertEqual(mkdir(item + "/new", 0o755), 0) }),
            ("added link", { _, item in XCTAssertEqual(symlink("foreign", item + "/sub/new"), 0) }),
            ("removed file", { _, item in XCTAssertEqual(unlink(item + "/sub/child"), 0) }),
            ("removed link", { _, item in XCTAssertEqual(unlink(item + "/link"), 0) }),
            ("removed folder", { root, item in XCTAssertEqual(rename(item + "/sub", root + "/sub"), 0) }),
            ("missing root", { _, item in XCTAssertEqual(rename(item, item + "-"), 0) })
        ]
        // These run in the first report after all 8 bytes of "file" were written, in any order of the
        // files. It comes from copying the data, before the source is compared again.
        let duringRead = ["read: same size and time", "read: longer", "read: replaced", "read: attribute"]
        let during: [Case] = [
            ("read: same size and time", { _, item in try overwriteKeepingTime(item + "/file") }),
            ("read: longer", { _, item in try append("x", to: item + "/file") }),
            ("read: replaced", before[1].change),
            ("read: removed", { root, item in XCTAssertEqual(rename(item + "/file", root + "/moved"), 0) }),
            ("read: attribute", { _, item in XCTAssertEqual(setxattr(item + "/file", "com.example.new", "x", 1, 0, 0), 0) }),
            ("read: added", { _, item in try put(item + "/sub/new", "foreign") }),
            ("read: changed empty file", { _, item in try append("x", to: item + "/empty") })
        ]
        for (index, (name, change)) in (before + during).enumerated() {
            let isBefore = index < before.count
            let move = try fixture(), root = move.root.path, item = move.item, once = OnceFlag()
            let copiedFile = move.copy + "/file"
            try makeSmallTree(at: item)
            let tree = try move.list()
            if isBefore { try change(root, item) }
            let changes = StateLog()
            if isBefore { changes.set(try treeState(root, .removal)) }
            let error = thrown {
                _ = try move.copy(tree) { _ in
                    guard !isBefore, (try? status(copiedFile))?.st_size == 8, once.claim() else { return }
                    do { try change(root, item); changes.set(try treeState(item)) } catch { XCTFail("\(name): \(error)") }
                }
            }
            if !isBefore { XCTAssertTrue(once.isClaimed, name) }
            // A later check would find the change too, but with another error.
            if duringRead.contains(name) {
                XCTAssertEqual(text(error), text(FileManagerError.copySourceChanged(URL(exactPath: item + "/file"))), name)
            }
            switch error {
            case FileManagerError.copySourceChanged?, FileManagerError.itemChangedSinceOperation?: break
            case FileManagerError.copyFailed(let url, ENOENT)? where name == "missing root": XCTAssertEqual(url.path, item)
            default: XCTFail("\(name): \(text(error))")
            }
            XCTAssertTrue(move.discardCopy(), name)
            XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], name)
            XCTAssertEqual(isBefore ? try treeState(root, .removal) : try treeState(item), changes.value, name)
        }
    }

    /// `copyfile` finds folders by their paths. Another folder there for a moment must not be copied,
    /// even if everything is back when the source is checked again.
    func testFilesFromAFolderThatWasReplacedForAMomentAreRefused() throws {
        let move = try fixture(), item = move.item, other = move.root.path + "/other", away = move.root.path + "/away"
        for folder in [item, item + "/sub", other] { XCTAssertEqual(mkdir(folder, 0o755), 0) }
        for number in 1...4 {
            try put(item + "/sub/\(number)", "contents")
            try put(other + "/\(number)", "foreign!")
        }
        let tree = try move.list(), once = OnceFlag()
        let error = thrown {
            _ = try move.copy(tree) { _ in
                guard once.claim() else { return }
                XCTAssertEqual(rename(item + "/sub", away), 0)
                XCTAssertEqual(rename(other, item + "/sub"), 0)
            }
        }
        XCTAssertEqual(rename(item + "/sub", other), 0)
        XCTAssertEqual(rename(away, item + "/sub"), 0)
        guard case FileManagerError.copySourceChanged(let url)? = error else { return XCTFail(text(error)) }
        XCTAssertTrue(url.path.hasPrefix(item + "/sub/"), url.path)
        XCTAssertTrue(move.discardCopy())
        XCTAssertEqual(try listedNames(atPath: move.target.url.path), [])
        for number in 1...4 { XCTAssertEqual(try String(contentsOfFile: item + "/sub/\(number)", encoding: .utf8), "contents") }
    }

    /// The change happens when all bytes are first reported, so the whole copy is compared after it.
    func testChangedCopyIsNeverComplete() throws {
        // "first" is the file that was copied first. It depends on the order in the folder.
        typealias Case = (name: String, changed: String, kept: [String],
                          change: @Sendable (_ root: String, _ copy: String, _ first: String) throws -> Void)
        let cases: [Case] = [
            ("added file", "0", ["0"], { _, copy, _ in try put(copy + "/0", "foreign") }),
            ("added ._ file", "._0", ["._0", "0"], { _, copy, _ in
                try put(copy + "/._0", appleDouble)
                try put(copy + "/0", "foreign")
            }),
            ("added folder", "ž", ["ž"], { _, copy, _ in XCTAssertEqual(mkdir(copy + "/ž", 0o755), 0) }),
            ("removed", "first", [], { root, _, first in XCTAssertEqual(rename(first, root + "/moved"), 0) }),
            ("replaced", "first", ["first"], { root, _, first in
                replaceFile(at: URL(exactPath: first), with: "contents", temporary: URL(exactPath: root))
            }),
            ("replaced by a link", "first", ["first"], { root, _, first in
                XCTAssertEqual(rename(first, root + "/moved"), 0)
                XCTAssertEqual(symlink(root + "/moved", first), 0)
            }),
            ("longer", "first", ["first"], { _, _, first in try append("x", to: first) }),
            ("renamed", "first", ["5"], { _, copy, first in XCTAssertEqual(rename(first, copy + "/5"), 0) })
        ]
        for (name, changed, kept, change) in cases {
            let move = try fixture(), root = move.root.path, copy = move.copy
            XCTAssertEqual(mkdir(move.item, 0o755), 0)
            for number in 1...4 { try put(move.item + "/\(number)", "contents") }
            let tree = try move.list(), before = try treeState(move.source.url.path), size = tree.size, once = OnceFlag()
            let first = OnceFlag(), firstName = NameBox()
            let error = thrown {
                _ = try move.copy(tree) { report in
                    if first.claim() { firstName.value = (try? listedNames(atPath: copy))?.first }
                    guard report.completedBytes == size, once.claim(), let name = firstName.value else { return }
                    do { try change(root, copy, copy + "/" + name) } catch { XCTFail("\(name): \(error)") }
                }
            }
            XCTAssertTrue(once.isClaimed, name)
            let firstCopied = try XCTUnwrap(firstName.value, name)
            let changedName = changed == "first" ? firstCopied : changed
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: copy + "/" + changedName))), name)
            XCTAssertFalse(move.discardCopy(), name)
            XCTAssertEqual(kept.isEmpty ? [] : try listedNames(atPath: copy), kept.map { $0 == "first" ? firstCopied : $0 }, name)
            if kept.isEmpty { XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], name) }
            XCTAssertEqual(try treeState(move.source.url.path), before, name)
        }
    }

    func testCancellationInsideACopyLeavesNothing() async throws {
        for kind in ["file", "folder", "links"] {
            let move = try fixture()
            if kind == "file" { try randomData(4 * 1_024 * 1_024).write(to: URL(exactPath: move.item)) } else {
                XCTAssertEqual(mkdir(move.item, 0o755), 0)
                try put(move.item + "/first", "contents")
                for number in 1...5 { XCTAssertEqual(symlink("missing", move.item + "/link \(number)"), 0) }
                if kind == "folder" { for number in 1...5 { try put(move.item + "/\(number)", "contents") } }
            }
            let before = try treeState(move.source.url.path), tree = try move.list()
            let error = await Task { @MainActor in
                thrown { _ = try move.copy(tree) { _ in withUnsafeCurrentTask { $0?.cancel() } } }
            }.value
            XCTAssertTrue(error is CancellationError, "\(kind): \(text(error))")
            XCTAssertTrue(move.discardCopy(), kind)
            XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], kind)
            XCTAssertEqual(try treeState(move.source.url.path), before, kind)
        }
    }

    // MARK: Removing

    func testRemovalUsesEveryExactItemOnceBeforeItsFolder() throws {
        let move = try fixture()
        try makeMovableTree(at: move.item)
        try put(move.source.url.path + "/neighbour", "foreign")
        try put(move.source.url.path + "/item2", "foreign")
        let neighbours = try treeState(move.source.url.path).filter { !($0.key + "/").hasPrefix("item/") && $0.key != "" }
        let expected = try treeState(move.item).map { key, state in
            "item\(key.isEmpty ? "" : "/" + key) \(state.hasPrefix("folder") ? AT_REMOVEDIR : 0)"
        }
        let tree = try move.list(), log = move.recordRemovals()
        var links: Set<FileObjectIdentity> = []
        try tree.remove(removedLinks: &links, calls: move.calls)
        XCTAssertEqual(log.steps.sorted(), expected.sorted())
        for (index, step) in log.steps.enumerated() where step.hasSuffix(" \(AT_REMOVEDIR)") {
            let folder = String(step.dropLast("\(AT_REMOVEDIR)".count + 1)) + "/"
            XCTAssertFalse(log.steps.dropFirst(index).contains { $0.hasPrefix(folder) }, folder)
        }
        XCTAssertEqual(links.count, 1, "Only the hard link")
        XCTAssertEqual(try treeState(move.source.url.path).filter { $0.key != "" }, neighbours)
    }

    /// A failure is unchanged only if the first item is still exactly as it was. Nothing is removed after a failure.
    func testEveryFailedRemovalStopsAndSaysWhetherAnythingIsGone() throws {
        let paths = ["/empty", "/file", "/link", "/sub/child", "/sub", ""]
        for number in 1...6 {
            for kind in ["refused", "done", "changed", "attribute"] {
                let move = try fixture(), description = "\(number) \(kind)"
                try makeSmallTree(at: move.item)
                let before = try treeState(move.item)
                let tree = try move.list(), log = move.recordRemovals { step, folder, name, flags in
                    guard step == number else { return nil }
                    switch kind {
                    case "done": XCTAssertEqual(unlinkat(folder, name, flags), 0)
                    case "changed": XCTAssertEqual(fchmodat(folder, name, 0o700, AT_SYMLINK_NOFOLLOW), 0)
                    case "attribute":
                        let file = openat(folder, name, O_RDONLY | O_SYMLINK)
                        XCTAssertEqual(fsetxattr(file, "com.example.new", "x", 1, 0, 0), 0)
                        close(file)
                    default: break
                    }
                    return EIO
                }
                var links: Set<FileObjectIdentity> = []
                let failure = try XCTUnwrap(thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure)
                let item = URL(exactPath: move.item + paths[number - 1])
                XCTAssertEqual(failure.isUnchanged, number == 1 && kind == "refused", description)
                XCTAssertEqual(failure.item.path, item.path, description)
                XCTAssertEqual(text(failure.cause), text(FileManagerError.moveFailed(item, EIO)), description)
                XCTAssertEqual(log.steps.count, number, description)
                let left = kind == "done" && number == 6 ? [:] : try treeState(move.item, .contents)
                let removed = paths.prefix(kind == "done" ? number : number - 1).map { $0.isEmpty ? "" : String($0.dropFirst()) }
                XCTAssertEqual(Set(left.keys), Set(before.keys).subtracting(removed), description)
                if failure.isUnchanged { XCTAssertEqual(try treeState(move.item), before, description) }
            }
        }
    }

    /// The real system refuses these. Nothing is ever unlocked and no permission is changed.
    func testRemovalNeverUnlocksAnything() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores permissions")
        for (name, path, code) in [("locked", "/empty", EPERM), ("append-only", "/empty", EPERM), ("locked link", "/link", EPERM),
                                   ("0555 folder", "/empty", EACCES), ("locked folder", "/empty", EPERM),
                                   ("access list", "/empty", EACCES)] {
            let move = try fixture()
            try makeSmallTree(at: move.item)
            switch name {
            case "locked": XCTAssertEqual(chflags(move.item + path, UInt32(UF_IMMUTABLE)), 0)
            case "append-only": XCTAssertEqual(chflags(move.item + path, UInt32(UF_APPEND)), 0)
            case "locked link": XCTAssertEqual(lchflags(move.item + path, UInt32(UF_IMMUTABLE)), 0)
            case "0555 folder": XCTAssertEqual(chmod(move.item, 0o555), 0)
            case "locked folder": XCTAssertEqual(chflags(move.item, UInt32(UF_IMMUTABLE)), 0)
            default:
                setACL("deny:delete_child", at: URL(exactPath: move.item))
                setACL("deny:delete", at: URL(exactPath: move.item + path))
            }
            // The complete list would refuse this before anything changed.
            let before = try treeState(move.root.path), tree = try move.list(requiresRemoval: false)
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            XCTAssertEqual(text(failure?.cause), text(FileManagerError.moveFailed(URL(exactPath: move.item + path), code)), name)
            let after = try treeState(move.root.path)
            XCTAssertEqual(failure?.isUnchanged, name != "locked link", name)
            if name == "locked link" {
                XCTAssertEqual(try status(move.item + path).st_flags, UInt32(UF_IMMUTABLE), name)
                XCTAssertEqual(try listedNames(atPath: move.item), ["link", "sub"], name)
            } else {
                XCTAssertEqual(after, before, name)
            }
        }
    }

    /// Another app changes something just before the step `number`. It always stays, with everything after it.
    func testRemovalNeverRemovesAForeignOrChangedItem() throws {
        typealias Case = (name: String, number: Int, item: String, cause: String,
                          change: @Sendable (_ root: String, _ item: String) throws -> Void)
        let cases: [Case] = [
            ("changed file", 1, "/file", "/file", { _, item in try overwriteKeepingTime(item + "/file") }),
            ("replaced file", 1, "/file", "/file", { root, item in
                replaceFile(at: URL(exactPath: item + "/file"), with: "contents", temporary: URL(exactPath: root))
            }),
            ("missing file", 1, "/file", "/file", { root, item in XCTAssertEqual(rename(item + "/file", root + "/moved"), 0) }),
            ("locked file", 1, "/file", "/file", { _, item in XCTAssertEqual(chflags(item + "/file", UInt32(UF_IMMUTABLE)), 0) }),
            ("folder instead of a link", 2, "/link", "/link", { _, item in
                XCTAssertEqual(unlink(item + "/link"), 0)
                XCTAssertEqual(mkdir(item + "/link", 0o755), 0)
                try put(item + "/link/foreign", "foreign")
            }),
            ("replaced link", 2, "/link", "/link", { _, item in
                XCTAssertEqual(unlink(item + "/link"), 0)
                XCTAssertEqual(symlink("sub", item + "/link"), 0)
            }),
            ("link instead of a folder", 3, "/sub", "/sub", { root, item in
                XCTAssertEqual(rename(item + "/sub", root + "/moved"), 0)
                XCTAssertEqual(symlink(root + "/moved", item + "/sub"), 0)
            }),
            ("equal folder", 3, "/sub", "/sub", { root, item in
                XCTAssertEqual(rename(item + "/sub", root + "/moved"), 0)
                XCTAssertEqual(mkdir(item + "/sub", 0o755), 0)
                XCTAssertEqual(link(root + "/moved/child", item + "/sub/child"), 0)
            }),
            ("added to an untouched folder", 3, "/sub", "/sub", { _, item in try put(item + "/sub/new", "foreign") }),
            ("added to the open folder", 4, "/sub", "/sub/new", { _, item in try put(item + "/sub/new", "foreign") }),
            ("added ._ file", 4, "/sub", "/sub/._child", { _, item in try put(item + "/sub/._child", "foreign") }),
            ("added to the root", 4, "", "/new", { _, item in XCTAssertEqual(mkdir(item + "/new", 0o755), 0) }),
            ("mode of an emptied folder", 4, "/sub", "/sub", { _, item in XCTAssertEqual(chmod(item + "/sub", 0o700), 0) }),
            ("attribute of the root", 5, "", "", { _, item in XCTAssertEqual(chmod(item, 0o700), 0) })
        ]
        for (name, number, item, cause, change) in cases {
            let move = try fixture(), root = move.root.path, path = move.item, changes = StateLog()
            try makeSmallTree(at: path)
            let tree = try move.list(), log = move.recordRemovals { step, folder, name, flags in
                guard step == number else { return nil }
                // The step itself still succeeds, and the change comes right after it.
                let code = unlinkat(folder, name, flags) == 0 ? 0 : errno
                do { try change(root, path); changes.set(try treeState(root, .removal)) } catch { XCTFail("\(error)") }
                return code
            }
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            XCTAssertEqual(failure?.item.path, path + item, name)
            XCTAssertEqual(text(failure?.cause), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: path + cause))), name)
            XCTAssertEqual(failure?.isUnchanged, false, name)
            // "added to the root" is found only after the whole folder "sub" was removed.
            let isLater = name == "added to the root"
            XCTAssertEqual(log.steps.count, number + (isLater ? 1 : 0), "\(name): \(log.steps)")
            let after = try treeState(root, .removal)
            XCTAssertEqual(after, changes.value.filter { !isLater || $0.key != "source/item/sub" }, name)
        }

        // Before the first step, nothing is removed.
        for place in ["/new", "/sub/new"] {
            let move = try fixture()
            try makeSmallTree(at: move.item)
            let tree = try move.list(), log = move.recordRemovals()
            try put(move.item + place, "foreign")
            let before = try treeState(move.root.path)
            XCTAssertEqual(text(thrown { try tree.requireUnchanged() }),
                           text(FileManagerError.itemChangedSinceOperation(URL(exactPath: move.item + place))))
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            if place == "/new" {
                XCTAssertEqual(failure?.isUnchanged, true)
                XCTAssertEqual(log.steps, [])
                XCTAssertEqual(try treeState(move.root.path), before)
            } else {
                XCTAssertEqual(failure?.item.path, move.item + "/sub")
                XCTAssertEqual(failure?.isUnchanged, false)
            }
            XCTAssertEqual(try String(contentsOfFile: move.item + place, encoding: .utf8), "foreign")
        }
    }

    /// `stat` is not compared completely here: on a network volume, after another hard link was
    /// removed, and after a folder was emptied. The attributes are always compared.
    private func verifyChangedAttributeStopsRemoval(of changed: String, on volume: VerifiedTree.Volume? = nil,
                                                    create: (String) throws -> Void) throws {
        let move = try fixture(), item = move.item, path = item + changed, changes = StateLog()
        if volume == nil { XCTAssertEqual(try volumeType(move.source.url.path), "apfs") }
        XCTAssertEqual(mkdir(item, 0o755), 0)
        try create(item)
        let tree = try VerifiedTree("item", in: move.source, on: volume ?? move.sourceVolume, requiresRemoval: true)
        let log = move.recordRemovals { step, folder, name, flags in
            // A network volume only renames a file that is still open.
            if flags == 0 { XCTAssertEqual(openDescriptors(of: name, in: folder), [], name) }
            let code = unlinkat(folder, name, flags) == 0 ? 0 : errno
            guard step == 1 else { return code }
            XCTAssertEqual(setxattr(path, "com.example.new", "x", 1, 0, XATTR_NOFOLLOW), 0)
            do { changes.set(try treeState(item)) } catch { XCTFail("\(error)") }
            return code
        }
        var links: Set<FileObjectIdentity> = []
        let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
        XCTAssertEqual(failure?.item.path, path)
        XCTAssertEqual(text(failure?.cause), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: path))))
        XCTAssertEqual(failure?.isUnchanged, false)
        XCTAssertEqual(log.steps.count, 1, "\(log.steps)")
        XCTAssertEqual(try? treeState(item), changes.value)
    }

    func testChangedAttributeOfAFileOnANetworkVolumeStopsRemoval() throws {
        try verifyChangedAttributeStopsRemoval(of: "/b", on: network) { item in
            // The first removed item is a link.
            XCTAssertEqual(symlink("missing", item + "/a"), 0)
            for name in ["b", "c"] { try put(item + "/" + name, "contents") }
        }
    }

    func testChangedAttributeOfAnotherHardLinkStopsRemoval() throws {
        try verifyChangedAttributeStopsRemoval(of: "/b") { item in
            for name in ["a", "c"] { try put(item + "/" + name, "contents") }
            XCTAssertEqual(link(item + "/a", item + "/b"), 0)
        }
    }

    func testChangedAttributeOfAnEmptiedFolderStopsRemoval() throws {
        try verifyChangedAttributeStopsRemoval(of: "/sub") { item in
            XCTAssertEqual(mkdir(item + "/sub", 0o755), 0)
            try put(item + "/sub/child", "contents")
        }
    }

    /// The open folders must still be at their places, up to the parent of the root.
    func testRemovalStopsInAFolderThatWasMoved() throws {
        for moved in ["item", "item/a", "item/a/b"] {
            let move = try fixture(), root = move.root.path, source = move.source.url.path
            for folder in ["item", "item/a", "item/a/b"] { XCTAssertEqual(mkdir(source + "/" + folder, 0o755), 0) }
            for number in 1...3 { try put(source + "/item/a/b/\(number)", "contents") }
            let tree = try move.list(), log = move.recordRemovals { step, folder, name, flags in
                let code = unlinkat(folder, name, flags) == 0 ? 0 : errno
                if step == 1 { XCTAssertEqual(rename(source + "/" + moved, root + "/moved"), 0) }
                return code
            }
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            XCTAssertEqual(failure?.item.path, source + "/item/a/b/2", moved)
            XCTAssertEqual(failure?.isUnchanged, false, moved)
            XCTAssertEqual(log.steps.count, 1, moved)
            XCTAssertEqual(try treeState(root + "/moved", .contents).keys.filter { $0.hasSuffix("2") || $0.hasSuffix("3") }.count, 2)
        }
        // Another folder at the place of the parent of the root
        let move = try fixture(), source = move.source.url.path
        try makeSmallTree(at: move.item)
        let tree = try move.list(), log = move.recordRemovals()
        XCTAssertEqual(rename(source, source + "-"), 0)
        let before = try treeState(source + "-")
        var links: Set<FileObjectIdentity> = []
        let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
        XCTAssertEqual(failure?.isUnchanged, true)
        XCTAssertEqual(log.steps, [])
        XCTAssertEqual(try treeState(source + "-"), before)
    }

    /// Removing one name changes the other names of the same file, in one source or in two of them.
    func testHardLinksThatWereRemovedHereAreTheOnlyAllowedChange() throws {
        for isForeign in [false, true] {
            let move = try fixture(), source = move.source.url.path, outside = move.root.path + "/outside"
            for name in ["first", "second"] {
                XCTAssertEqual(mkdir(source + "/" + name, 0o755), 0)
                for file in ["a", "b"] {
                    if name == "first", file == "a" { try put(source + "/first/a", "contents") }
                    else { XCTAssertEqual(link(source + "/first/a", source + "/\(name)/\(file)"), 0) }
                }
            }
            XCTAssertEqual(link(source + "/first/a", outside), 0)
            let first = try move.list("first"), second = try move.list("second")
            var links: Set<FileObjectIdentity> = []
            try first.remove(removedLinks: &links, calls: move.calls)
            XCTAssertEqual(links, [try FileObjectIdentity.capture(at: URL(exactPath: outside))])
            XCTAssertNotNil(thrown { try second.requireUnchanged() })
            if isForeign { try append("x", to: outside) }
            let error = thrown { try second.requireUnchanged(removedLinks: links) }
            let failure = thrown { try second.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            if isForeign {
                XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: source + "/second/a"))))
                XCTAssertEqual(failure?.isUnchanged, true)
                XCTAssertEqual(try listedNames(atPath: source + "/second"), ["a", "b"])
            } else {
                XCTAssertNil(error, text(error))
                XCTAssertNil(failure, text(failure?.cause))
                XCTAssertEqual(try listedNames(atPath: source), [])
            }
            XCTAssertEqual(try String(contentsOfFile: outside, encoding: .utf8), isForeign ? "contentsx" : "contents")
        }
    }

    /// Only exFAT and FAT, only after ENOENT, only once and only for the same unchanged item
    func testOtherFormOfANameIsTriedOnlyOnce() throws {
        let composed = "příliš".precomposedStringWithCanonicalMapping, decomposed = composed.decomposedStringWithCanonicalMapping
        for (volume, name, code, kind) in [
            (fat, composed, ENOENT, "other"), (fat, decomposed, ENOENT, "other"), (fat, composed, ENOENT, "none"),
            (fat, "plain", ENOENT, "none"), (fat, composed, EACCES, "none"), (fat, composed, ENOENT, "changed"),
            (fat, composed, ENOENT, "removed"), (VerifiedTree.Volume(type: "apfs", storage: .supported), composed, ENOENT, "none"),
            (network, composed, ENOENT, "none")
        ] as [(VerifiedTree.Volume, String, Int32, String)] {
            for isFolder in [false, true] {
                let move = try fixture(), path = move.source.url.path + "/" + name
                let description = "\(volume.type) \(escaped(name)) \(code) \(kind) \(isFolder)"
                if isFolder { XCTAssertEqual(mkdir(path, 0o755), 0) } else { try put(path, "contents") }
                let tree = try VerifiedTree(name, in: move.source, on: volume), log = move.recordRemovals { step, folder, name, flags in
                    if step == 2, kind == "other" { return nil }
                    if kind == "changed" { XCTAssertEqual(fchmodat(folder, name, 0o700, 0), 0) }
                    if kind == "removed" { XCTAssertEqual(unlinkat(folder, name, flags), 0) }
                    return code
                }
                let before = try treeState(move.source.url.path)
                var links: Set<FileObjectIdentity> = []
                let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
                let triesOther = volume.isFAT && code == ENOENT && name != "plain" && (kind == "other" || kind == "none")
                let other = name.utf8.elementsEqual(composed.utf8) ? decomposed : composed
                XCTAssertEqual(log.names.map { Array($0.utf8) }, ([name] + (triesOther ? [other] : [])).map { Array($0.utf8) },
                               description)
                XCTAssertEqual(failure.map(\.isUnchanged), kind == "other" ? nil : kind == "none", description)
                if kind == "none" { XCTAssertEqual(try treeState(move.source.url.path), before, description) }
                if kind == "other" { XCTAssertEqual(try listedNames(atPath: move.source.url.path), [], description) }
            }
        }
    }

    func testAttributeFilesAreNeverRemovedAlone() throws {
        // A volume without its own attributes: the file belongs to the system and is not in the list.
        for kind in ["removed by the system", "left", "ordinary"] {
            let move = try fixture()
            XCTAssertEqual(mkdir(move.item, 0o755), 0)
            for name in ["a", "b"] { try put(move.item + "/" + name, "contents") }
            try put(move.item + "/._b", appleDouble)
            let item = move.item, tree = try VerifiedTree("item", in: move.source, on: fat)
            let log = move.recordRemovals { step, _, name, _ in
                if step == 1, kind == "ordinary" { try? put(item + "/._b", "ordinary", replacing: true) }
                if name == "b", kind == "removed by the system" { XCTAssertEqual(unlink(item + "/._b"), 0) }
                return nil
            }
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            switch kind {
            case "removed by the system":
                XCTAssertNil(failure, text(failure?.cause))
                XCTAssertEqual(try listedNames(atPath: move.source.url.path), [])
            case "left":
                XCTAssertEqual(failure?.item.path, item)
                XCTAssertEqual(text(failure?.cause), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: item + "/._b"))))
                XCTAssertEqual(try listedNames(atPath: item), ["._b"])
            default:
                XCTAssertEqual(failure?.item.path, item + "/b")
                XCTAssertEqual(text(failure?.cause), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: item + "/._b"))))
                XCTAssertEqual(try listedNames(atPath: item), ["._b", "b"])
            }
            XCTAssertFalse(log.names.contains("._b"), kind)
            if let failure { XCTAssertFalse(failure.isUnchanged) }
        }

        // On a network volume, the system can remove "._b" with "b", but nothing else may be missing.
        for (volume, missing, isAllowed) in [(network, "._b", true), (network, "c", false),
                                             (VerifiedTree.Volume(type: "apfs", storage: .supported), "._b", false)] {
            let move = try fixture(), item = move.item, description = "\(volume.type) \(missing)"
            XCTAssertEqual(mkdir(item, 0o755), 0)
            for name in ["._b", "a", "b", "c"] { try put(item + "/" + name, name) }
            let tree = try VerifiedTree("item", in: move.source, on: volume), log = move.recordRemovals { _, _, name, _ in
                if name == "b" { XCTAssertEqual(unlink(item + "/" + missing), 0) }
                return nil
            }
            var links: Set<FileObjectIdentity> = []
            let failure = thrown { try tree.remove(removedLinks: &links, calls: move.calls) } as? TreeRemovalFailure
            if isAllowed {
                XCTAssertNil(failure, "\(description): \(text(failure?.cause))")
                XCTAssertEqual(log.names, ["a", "b", "c", "item"], description)
                XCTAssertEqual(try listedNames(atPath: move.source.url.path), [], description)
            } else {
                XCTAssertEqual(text(failure?.cause),
                               text(FileManagerError.itemChangedSinceOperation(URL(exactPath: item + "/" + missing))), description)
                XCTAssertEqual(failure?.isUnchanged, false, description)
                XCTAssertTrue(FileManager.default.fileExists(atPath: item), description)
            }
        }
    }

    // MARK: Writing to the disk

    func testFoldersAreFlushedFromTheDeepestAndThenTheVolumeOnce() throws {
        for (name, code, full) in [("works", 0, true), ("works", 0, false), ("unsupported", ENOTSUP, true), ("unsupported", ENOTTY, false),
                                   ("unsupported", EINVAL, true), ("unsupported full", ENOTSUP, true), ("failed", EIO, true),
                                   ("failed", EIO, false), ("failed", ENOSPC, false)] as [(String, Int32, Bool)] {
            for hasFile in [true, false] {
                let move = try fixture(), description = "\(name) \(code) \(full) \(hasFile)"
                try makeFlushTree(at: move.item, hasFile: hasFile)
                XCTAssertEqual(symlink("missing", move.source.url.path + "/link"), 0)
                let copies = [try move.copy(try move.list()), try move.copy(try move.list("link"))]
                let before = try treeState(move.root.path), log = StepLog(), target = move.target.url.path
                move.calls.flush = { descriptor, isFull in
                    log.add("\(isFull ? "full" : "fsync") \(String(path(of: descriptor).dropFirst(target.utf8.count)))", "")
                    if name == "unsupported full" { return isFull ? code : 0 }
                    return isFull == full ? code : 0
                }
                let error = thrown { try FileOperationEngine.flush(copies, calls: move.calls) }
                let last = hasFile ? "/item/a/b/file" : ""
                var expected = ["fsync /item/a/b", "fsync /item/a", "fsync /item/c", "fsync /item", "fsync ", "full " + last]
                var failed: String?
                if full, name.hasPrefix("unsupported") { expected.append("fsync " + last) }
                if name == "failed" {
                    failed = full ? last : "/item/a/b"
                    if !full { expected = ["fsync /item/a/b"] }
                }
                XCTAssertEqual(log.steps, expected, description)
                XCTAssertEqual(text(error), failed.map { text(FileManagerError.writeFailed(URL(exactPath: target + $0), code)) } ?? "no error",
                               description)
                XCTAssertEqual(try treeState(move.root.path), before, description)
            }
        }
        // If the file cannot be flushed at all, its data may not be on the disk. A folder is different.
        for hasFile in [true, false] {
            let move = try fixture()
            try makeFlushTree(at: move.item, hasFile: hasFile)
            let copy = try move.copy(try move.list())
            move.calls.flush = { _, _ in ENOTSUP }
            XCTAssertEqual(text(thrown { try FileOperationEngine.flush([copy], calls: move.calls) }), hasFile
                ? text(FileManagerError.writeFailed(URL(exactPath: move.copy + "/a/b/file"), ENOTSUP)) : "no error")
            // Another item is never flushed instead.
            XCTAssertEqual(rename(move.copy + "/a/b", move.root.path + "/b"), 0)
            XCTAssertEqual(mkdir(move.copy + "/a/b", 0o755), 0)
            XCTAssertNotNil(thrown { try FileOperationEngine.flush([copy], calls: move.calls) })
            // The real calls
            XCTAssertEqual(FileOperationCalls().flush(copy.parent.descriptor, false), 0)
            XCTAssertEqual(FileOperationCalls().flush(copy.parent.descriptor, true), 0)
            XCTAssertEqual(FileOperationCalls().flush(-1, false), EBADF)
            XCTAssertEqual(FileOperationCalls().flush(-1, true), EBADF)
        }
    }

    // MARK: Sources of one batch

    func testOverlappingSourcesAreRefusedInAnyOrder() throws {
        let move = try fixture(), root = move.source.url
        func url(_ path: String) -> URL { path.hasPrefix("/") ? URL(exactPath: path) : URL(exactPath: root.path + "/" + path) }
        try makeSmallTree(at: url("F").path)
        XCTAssertEqual(mkdir(url("F/sub/deep").path, 0o755), 0)
        try put(url("F/sub/deep/x").path, "x")
        try makeSmallTree(at: url("F2").path)
        try put(url("žába".precomposedStringWithCanonicalMapping).path, "x")
        try put(url("other").path, "x")
        XCTAssertEqual(link(url("other").path, url("hard").path), 0)
        XCTAssertEqual(link(url("other").path, url("F2/other").path), 0)
        XCTAssertEqual(symlink("F", url("alias").path), 0)
        let isCaseSensitive = pathconf(root.path, _PC_CASE_SENSITIVE) == 1
        let refused: [([String], String)] = [
            (["F", "F/file"], "F/file"), (["F", "other", "F/sub/deep/x"], "F/sub/deep/x"), (["F", "F/sub"], "F/sub"),
            (["F", "F/link"], "F/link"), (["F", "alias/sub/deep/x"], "alias/sub/deep/x"), (["alias/sub", "F/sub/deep"], "F/sub/deep"),
            (["other", "other"], "other"), (["F/file", "alias/file"], "alias/file"), (["F", "F"], "F"),
            (["žába".precomposedStringWithCanonicalMapping, "žába".decomposedStringWithCanonicalMapping],
             "žába".decomposedStringWithCanonicalMapping)
        ] + (isCaseSensitive ? [] : [(["other", "OTHER"], "OTHER"), (["F", "f/sub"], "f/sub")])
        for (paths, expected) in refused {
            XCTAssertEqual(text(thrown { try FileOperationEngine.requireSeparate(paths.map(url)) }),
                           text(FileManagerError.unsafeDestination(url(expected))), "\(paths)")
            // In the other order, the same one is inside. Of two equal ones, the second one is refused.
            guard case FileManagerError.unsafeDestination? = thrown({ try FileOperationEngine.requireSeparate(paths.reversed().map(url)) })
            else { XCTFail("\(paths) reversed"); continue }
        }
        for paths in [[], ["F"], ["F", "F2", "other"], ["other", "hard", "F2/other"], ["alias", "F/file"], ["F", "alias"],
                      ["F/file", "F/sub", "F/empty"]] {
            XCTAssertNil(thrown { try FileOperationEngine.requireSeparate(paths.map(url)) }, "\(paths)")
        }
        XCTAssertEqual(text(thrown { try FileOperationEngine.requireSeparate([url("F"), url("missing")]) }),
                       text(FileManagerError.sourceMissing(url("missing"))))
    }

    // MARK: Whole move between volumes (G2a)

    func testVolumeMoveFreeDestinationBatchAndMixedWithSameVolume() async throws {
        // 1. Ordinary cross-volume batch: file, empty file, folder, symlink, two hard links
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try makeSmallTree(at: f.source + "/folder")
        try put(f.source + "/file", "hello")
        XCTAssertEqual(setxattr(f.source + "/file", "com.example.rc", "attr", 4, 0, 0), 0)
        try put(f.source + "/empty", "")
        XCTAssertEqual(symlink("missing/target", f.source + "/link"), 0)
        try put(f.source + "/hard1", "shared")
        XCTAssertEqual(link(f.source + "/hard1", f.source + "/hard2"), 0)
        let names = ["folder", "file", "empty", "link", "hard1", "hard2"]
        let before = try Dictionary(uniqueKeysWithValues: names.map { ($0, try treeState(f.source + "/" + $0, .copied)) })

        try await f.move(names.map { f.url("source/" + $0) })
        XCTAssertGreaterThan(f.flushLog.steps.count, 0)
        XCTAssertGreaterThan(f.removeLog.steps.count, 0)
        XCTAssertTrue(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), names.sorted())
        for name in names {
            XCTAssertEqual(try treeState(f.target + "/" + name, .copied), before[name], name)
        }

        // 2. Mixed batch: same-volume renamed item + cross-volume copied item (success)
        let mixed = try CrossVolumeFixture(in: fixtureRoot())
        try put(mixed.same + "/local", "local-data")
        try put(mixed.source + "/remote", "remote-data")
        let localBefore = try treeState(mixed.same + "/local", .copied)
        let remoteBefore = try treeState(mixed.source + "/remote", .copied)
        try await mixed.move([mixed.url("same/local"), mixed.url("source/remote")])
        XCTAssertTrue(mixed.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: mixed.same), [])
        XCTAssertEqual(try listedNames(atPath: mixed.source), [])
        XCTAssertEqual(try listedNames(atPath: mixed.target).sorted(), ["local", "remote"])
        XCTAssertEqual(try treeState(mixed.target + "/local", .copied), localBefore)
        XCTAssertEqual(try treeState(mixed.target + "/remote", .copied), remoteBefore)

        // 3. Mixed batch where a later item fails -> rolls back both renamed and copied items cleanly
        let failing = try CrossVolumeFixture(in: fixtureRoot())
        try put(failing.same + "/local", "local-data")
        try makeSmallTree(at: failing.source + "/remote")
        try put(failing.source + "/later", "later-data")
        try put(failing.target + "/later", "occupied")
        let failingBefore = try treeState(failing.root.path, .removal)
        let error = await failing.error {
            try await failing.move([failing.url("same/local"), failing.url("source/remote"), failing.url("source/later")])
        }
        XCTAssertEqual(text(error), text(FileManagerError.destinationExists(failing.url("target/later"))))
        XCTAssertFalse(failing.history.canUndo)
        XCTAssertEqual(try treeState(failing.root.path, .removal), failingBefore)
    }

    func testVolumeMoveRefusesNonEmptyForeignFolderAppearingBeforeCopy() async throws {
        for kind in ["file", "folder", "link"] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            switch kind {
            case "file": try put(f.source + "/item", "source-data")
            case "folder": try makeSmallTree(at: f.source + "/item")
            default: XCTAssertEqual(symlink("missing", f.source + "/item"), 0)
            }
            let sourceBefore = try treeState(f.source)
            let hooked = OnceFlag()
            let targetItem = f.target + "/item"
            f.fault = { event, _, _ in
                guard event == "beforeVolumeCopy", hooked.claim() else { return }
                XCTAssertEqual(mkdir(targetItem, 0o755), 0)
                try put(targetItem + "/foreign.txt", "foreign-content")
            }
            let error = await f.error { try await f.move([f.url("source/item")]) }
            XCTAssertTrue(hooked.isClaimed, kind)
            XCTAssertEqual(text(error), text(FileManagerError.destinationExists(f.url("target/item"))), kind)
            XCTAssertFalse(f.history.canUndo, kind)
            XCTAssertEqual(try treeState(f.source), sourceBefore, kind)
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], kind)
            XCTAssertEqual(try listedNames(atPath: targetItem), ["foreign.txt"], kind)
            XCTAssertEqual(try String(contentsOfFile: targetItem + "/foreign.txt", encoding: .utf8), "foreign-content", kind)
        }
    }

    func testVolumeMoveRefusesOverlappingSourcesInBothOrders() async throws {
        for reversed in [false, true] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try makeSmallTree(at: f.source + "/folder")
            let before = try treeState(f.root.path)
            let pair = [f.url("source/folder"), f.url("source/folder/sub")]
            let sources = reversed ? pair.reversed() : pair
            let error = await f.error { try await f.move(sources) }
            XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("source/folder/sub"))), "\(reversed)")
            XCTAssertFalse(f.history.canUndo, "\(reversed)")
            XCTAssertEqual(try treeState(f.root.path), before, "\(reversed)")
        }
    }

    func testVolumeMoveInsufficientSpaceChangesNothing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let file = f.source + "/huge"
        let fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, 1 << 50), 0)
        close(fd)
        let before = try treeState(f.root.path, .contents)
        let error = await f.error { try await f.move([f.url("source/huge")]) }
        XCTAssertEqual(text(error), text(FileManagerError.writeFailed(f.url("target/huge"), ENOSPC)))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.root.path, .contents), before)
    }

    func testVolumeMoveRemovalFailuresRespectTheBoundary() async throws {
        // (a) First remove fails with nothing changed -> full rollback including renamed item
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/local", "local")
            try put(f.source + "/remote", "remote")
            let before = try treeState(f.root.path, .removal)
            f.removeHook = { step, _, _, _ in step == 1 ? EPERM : nil }
            let error = await f.error { try await f.move([f.url("same/local"), f.url("source/remote")]) }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/remote"), EPERM)))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.root.path, .removal), before)
        }

        // (b) First remove fails AFTER really deleting the item -> NO rollback, partialUncertain
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/local", "local")
            try put(f.source + "/remote", "remote")
            let localBefore = try treeState(f.same + "/local", .copied)
            let remoteBefore = try treeState(f.source + "/remote", .copied)
            f.removeHook = { step, folder, name, flags in
                guard step == 1 else { return nil }
                XCTAssertEqual(unlinkat(folder, name, flags), 0)
                return EIO
            }
            let error = await f.error { try await f.move([f.url("same/local"), f.url("source/remote")]) }
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.same), [])
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try treeState(f.target + "/local", .copied), localBefore)
            XCTAssertEqual(try treeState(f.target + "/remote", .copied), remoteBefore)
            XCTAssertTrue(failure?.affectedPaths.contains(f.url("target/remote").standardizedFileURL) == true, text(error))
            XCTAssertTrue(failure?.affectedPaths.contains(f.url("target/local").standardizedFileURL) == true, text(error))
            XCTAssertEqual(failure?.uncertainPaths.map(plain), [plain(f.url("source/remote"))], text(error))
            XCTAssertEqual(
                failure?.affectedPaths.map(plain),
                [plain(f.url("target/local")), plain(f.url("target/remote")), plain(f.url("source/remote"))],
                text(error)
            )
        }

        // (c) k-th remove (2nd source) fails -> NO rollback, stops immediately, 3rd source untouched
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            for name in ["a", "b", "c"] { try put(f.source + "/" + name, "data-" + name) }
            let bBefore = try treeState(f.source + "/b")
            let cBefore = try treeState(f.source + "/c")
            let copiesBefore = try Dictionary(uniqueKeysWithValues: ["a", "b", "c"].map { ($0, try treeState(f.source + "/" + $0, .copied)) })
            f.removeHook = { step, _, _, _ in step == 2 ? EIO : nil }
            let error = await f.error { try await f.move(["a", "b", "c"].map { f.url("source/" + $0) }) }
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(f.removeLog.steps.count, 2, "\(f.removeLog.steps)")
            XCTAssertEqual(try listedNames(atPath: f.source).sorted(), ["b", "c"])
            XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
            XCTAssertEqual(try treeState(f.source + "/c"), cBefore)
            for name in ["a", "b", "c"] {
                XCTAssertEqual(try treeState(f.target + "/" + name, .copied), copiesBefore[name], name)
                XCTAssertTrue(failure?.affectedPaths.contains(f.url("target/" + name).standardizedFileURL) == true, text(error))
            }
            let message = plainMessage(failure?.localizedDescription ?? "")
            XCTAssertTrue(message.contains(plain(f.url("source/a"))), message)
            XCTAssertTrue(message.contains(plain(f.url("source/b"))), message)
            XCTAssertTrue(message.contains(plain(f.url("source/c"))), message)
            let expectedMessage = FileManagerError.partialMoveRemoval(
                item: f.url("source/b"),
                reason: FileManagerError.moveFailed(f.url("source/b"), EIO).localizedDescription,
                removed: f.url("source/a").path,
                partial: "—",
                untouched: "\(f.url("source/b").path), \(f.url("source/c").path)"
            ).localizedDescription + " — " + ["target/a", "target/b", "target/c"].map { f.url($0).path }.joined(separator: ", ")
            XCTAssertEqual(message, plainMessage(expectedMessage), message)
        }
    }

    func testVolumeMoveLockedSourceAndReadOnlyNestedFolderChangeNothing() async throws {
        try XCTSkipIf(geteuid() == 0, "root ignores permissions")
        // 1. Locked source
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/locked", "secret")
            XCTAssertEqual(chflags(f.source + "/locked", UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(f.source + "/locked", 0) }
            let before = try treeState(f.root.path)
            let error = await f.error { try await f.move([f.url("source/locked")]) }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/locked"), EPERM)))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.root.path), before)
        }

        // 2. Nested 0555 folder with child
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try makeSmallTree(at: f.source + "/folder")
            XCTAssertEqual(chmod(f.source + "/folder/sub", 0o555), 0)
            defer { _ = chmod(f.source + "/folder/sub", 0o755) }
            let before = try treeState(f.root.path)
            let error = await f.error { try await f.move([f.url("source/folder")]) }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/folder/sub/child"), EACCES)))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.root.path), before)
        }
    }

    func testVolumeMoveFailedFlushRollsBackCleanly() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/local", "local")
        try makeSmallTree(at: f.source + "/remote")
        let before = try treeState(f.root.path, .removal)
        f.flushHook = { _, _ in EIO }
        let error = await f.error { try await f.move([f.url("same/local"), f.url("source/remote")]) }
        XCTAssertNotNil(error)
        guard case FileManagerError.writeFailed(_, EIO)? = error as? FileManagerError else {
            return XCTFail("Expected writeFailed(_, EIO), got \(text(error))")
        }
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(
            f.removeLog.steps.sorted(),
            ["child 0", "empty 0", "file 0", "link 0", "remote \(AT_REMOVEDIR)", "sub \(AT_REMOVEDIR)"].sorted(),
            "Complete copy must be strictly removed"
        )
        XCTAssertEqual(f.removeLog.steps.last, "remote \(AT_REMOVEDIR)", "Root must be removed last")
        XCTAssertEqual(try treeState(f.root.path, .removal), before)
    }

    func testVolumeMoveCopyChangedBetweenTwoSourcesStopsRemoval() async throws {
        for deletesCopy in [true, false] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/a", "data-a")
            try put(f.source + "/b", "data-b")
            let aCopy = try treeState(f.source + "/a", .copied)
            let bBefore = try treeState(f.source + "/b")
            let targetB = f.target + "/b"
            let triggered = OnceFlag()
            f.fault = { event, source, _ in
                guard event == "beforeRemoveSource", source.lastPathComponent == "b", triggered.claim() else { return }
                if deletesCopy {
                    XCTAssertEqual(unlink(targetB), 0)
                } else {
                    try append("!", to: targetB)
                }
            }
            let error = await f.error { try await f.move([f.url("source/a"), f.url("source/b")]) }
            XCTAssertTrue(triggered.isClaimed, "\(deletesCopy)")
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, "\(deletesCopy): \(text(error))")
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.source), ["b"], "\(deletesCopy)")
            XCTAssertEqual(try treeState(f.source + "/b"), bBefore, "\(deletesCopy)")
            XCTAssertEqual(try treeState(f.target + "/a", .copied), aCopy, "\(deletesCopy)")
            if deletesCopy {
                XCTAssertEqual(try listedNames(atPath: f.target), ["a"])
                XCTAssertTrue(failure?.uncertainPaths.contains(f.url("target/b").standardizedFileURL) == true, text(error))
            } else {
                XCTAssertEqual(try String(contentsOfFile: targetB, encoding: .utf8), "data-b!")
            }
        }
    }

    func testVolumeMoveCancellationAtEveryStage() async throws {
        // 0. Cancel in the list (Task cancelled just before EXDEV enters listing)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try makeSmallTree(at: f.source + "/item")
            let before = try treeState(f.root.path)
            let hooked = OnceFlag()
            f.fault = { event, _, _ in
                guard event == "beforeMove", hooked.claim() else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let error = await f.error { try await f.move([f.url("source/item")]) }
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.root.path), before)
        }

        // 1. Cancel inside a 32 MB file (must finish < 2 s, copy smaller than source, cleaned up)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let file = f.source + "/large"
            let size = 32 * 1024 * 1024
            let chunk = Data(repeating: 0x5A, count: 1024 * 1024)
            let fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            XCTAssertGreaterThanOrEqual(fd, 0)
            for _ in 0..<32 { chunk.withUnsafeBytes { _ = write(fd, $0.baseAddress, chunk.count) } }
            close(fd)
            let before = try treeState(f.source, .contents)
            let control = LocalTransferControl()
            let cancelled = OnceFlag()
            let startedAt = LockedBox<Date>()
            let copiedSize = LockedBox<Int64>()
            let targetFile = f.target + "/large"
            let task = Task {
                try await LocalTransferControl.$current.withValue(control) {
                    try await f.move([f.url("source/large")]) { report in
                        guard let bytes = report.completedBytes, bytes > 0, bytes < Int64(size), cancelled.claim() else { return }
                        copiedSize.set((try? status(targetFile))?.st_size ?? bytes)
                        startedAt.set(Date())
                        control.cancel()
                    }
                }
            }
            let error = await f.error { try await task.value }
            let elapsed = startedAt.value.map { Date().timeIntervalSince($0) } ?? 99
            print("VOLUMEMOVE G2a cancel inside 32 MB file: \(String(format: "%.3f", elapsed)) s, copy size \(copiedSize.value ?? -1)")
            XCTAssertTrue(cancelled.isClaimed, "Cancellation must trigger inside the file")
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertLessThan(elapsed, 2.0)
            XCTAssertLessThan(copiedSize.value ?? Int64(size), Int64(size))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source, .contents), before)
        }

        // 2. Cancel just before the last point of cancellation -> full rollback
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "content")
            let before = try treeState(f.root.path, .removal)
            let hooked = OnceFlag()
            f.fault = { event, _, _ in
                guard event == "beforeFinishing", hooked.claim() else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let error = await f.error { try await f.move([f.url("source/item")]) }
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.root.path, .removal), before)
        }

        // 3. Cancel AFTER the last point of cancellation (direct Task.cancel + inside calls.remove) -> completes!
        for point in ["afterFinishing", "remove"] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "content")
            let expected = try treeState(f.source + "/item", .copied)
            let hooked = OnceFlag()
            if point == "afterFinishing" {
                f.fault = { event, _, _ in
                    guard event == "afterFinishing", hooked.claim() else { return }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            } else {
                f.removeHook = { step, _, _, _ in
                    if step == 1, hooked.claim() { withUnsafeCurrentTask { $0?.cancel() } }
                    return nil
                }
            }
            try await f.move([f.url("source/item")])
            XCTAssertTrue(hooked.isClaimed, point)
            XCTAssertTrue(f.history.canUndo, point)
            XCTAssertEqual(try listedNames(atPath: f.source), [], point)
            XCTAssertEqual(try treeState(f.target + "/item", .copied), expected, point)
        }
    }

    func testVolumeMoveEXDEVInRollbackNamesAllPlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/first", "first-data")
        try put(f.same + "/second", "second-data")
        let firstBefore = try treeState(f.same + "/first", .copied)
        let secondBefore = try treeState(f.same + "/second")
        let inRollback = OnceFlag()
        f.fault = { event, source, _ in
            if event == "beforeMove", source.lastPathComponent == "second" {
                _ = inRollback.claim()
                throw Injected()
            }
        }
        f.renameExclusivelyHook = { _, _, _, _ in inRollback.isClaimed ? EXDEV : nil }
        let error = await f.error { try await f.move([f.url("same/first"), f.url("same/second")]) }
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertTrue(failure?.affectedPaths.contains(f.url("target/first").standardizedFileURL) == true, text(error))
        XCTAssertEqual(
            failure?.affectedPaths.map(plain),
            [plain(f.url("target/first")), plain(f.url("same/first"))],
            text(error)
        )
        XCTAssertEqual(failure?.uncertainPaths.map(plain), [plain(f.url("same/first"))], text(error))
        XCTAssertTrue(failure?.localizedDescription.contains(String(cString: strerror(EXDEV))) == true, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.target + "/first", .copied), firstBefore)
        XCTAssertEqual(try treeState(f.same + "/second"), secondBefore)
        XCTAssertEqual(try listedNames(atPath: f.same), ["second"])
    }

    func testVolumeMove300SmallFilesUnder256DescriptorLimit() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        var sources: [URL] = []
        for i in 0..<300 {
            let name = String(format: "f%03d", i)
            try put(f.source + "/" + name, "v\(i)")
            sources.append(f.url("source/" + name))
        }
        let before = try treeState(f.source, .copied).filter { !$0.key.isEmpty }
        XCTAssertEqual(before.count, 300)
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        var limited = original
        limited.rlim_cur = min(original.rlim_cur, 256)
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limited), 0)
        defer { _ = setrlimit(RLIMIT_NOFILE, &original) }

        try await f.move(sources)
        XCTAssertEqual(f.removeLog.steps.count, 300)
        XCTAssertTrue(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try treeState(f.target, .copied).filter { !$0.key.isEmpty }, before)
    }

    func testVolumeMoveENOTSUPThenEXDEVFromRenameAndChangedSide() async throws {
        // 1. renameExclusively returns ENOTSUP, then rename returns EXDEV -> cross-volume copy succeeds
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "via-rename")
            let expected = try treeState(f.source + "/item", .copied)
            let renameCalled = OnceFlag()
            f.renameExclusivelyHook = { _, _, _, _ in ENOTSUP }
            f.renameHook = { _, _, _, _ in
                _ = renameCalled.claim()
                return EXDEV
            }
            try await f.move([f.url("source/item")])
            XCTAssertTrue(renameCalled.isClaimed)
            XCTAssertEqual(f.removeLog.steps.count, 1)
            XCTAssertTrue(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try treeState(f.target + "/item", .copied), expected)
        }

        // 2. Source replaced with different identity just before EXDEV -> itemChangedSinceOperation, nothing copied
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "original")
            let sourcePath = f.source + "/item"
            let replaced = OnceFlag()
            f.renameExclusivelyHook = { _, _, _, _ in
                if replaced.claim() {
                    XCTAssertEqual(unlink(sourcePath), 0)
                    try? put(sourcePath, "foreign")
                }
                return EXDEV
            }
            let error = await f.error { try await f.move([f.url("source/item")]) }
            XCTAssertTrue(replaced.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try String(contentsOfFile: sourcePath, encoding: .utf8), "foreign")
        }

        // 3. Target directory replaced with different identity just before EXDEV -> itemChangedSinceOperation, nothing copied
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "original")
            let sourceBefore = try treeState(f.source)
            let targetPath = f.target
            let displaced = f.root.path + "/old-target"
            let replaced = OnceFlag()
            f.renameExclusivelyHook = { _, _, _, _ in
                if replaced.claim() {
                    XCTAssertEqual(rename(targetPath, displaced), 0)
                    XCTAssertEqual(mkdir(targetPath, 0o755), 0)
                }
                return EXDEV
            }
            let error = await f.error { try await f.move([f.url("source/item")]) }
            XCTAssertTrue(replaced.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("target"))))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try treeState(f.source), sourceBefore)
            XCTAssertEqual(try listedNames(atPath: targetPath), [])
            XCTAssertEqual(try listedNames(atPath: displaced), [])
        }

        // 4. Both languages for partialMoveRemoval contain all parts and no format placeholders
        let item = URL(exactPath: "/xy/src/a")
        let error = FileManagerError.partialMoveRemoval(
            item: item, reason: "reason-text", removed: "/xy/src/0", partial: "/xy/src/a", untouched: "/xy/src/b")
        for language in ["en", "cs"] {
            let message = error.message(locale: Locale(identifier: language))
            for part in [item.path, "reason-text", "/xy/src/0", "/xy/src/b"] {
                XCTAssertTrue(message.contains(part), "\(language): \(message)")
            }
            XCTAssertFalse(message.contains("%@"), "\(language): \(message)")
            XCTAssertFalse(message.contains("file.error."), "\(language): \(message)")
        }
    }

    // MARK: Fourth Audit points 2-5 (G2a-2)

    /// Point 2(b) and 2(c): overlapping sources after a same-volume rename, and alias switched mid-batch.
    func testVolumeMoveOverlappingSourcesAfterSameVolumeAndSwitchedAlias() async throws {
        // 2(b): [same/local, source/folder, source/folder/sub] and with last two swapped
        for swapped in [false, true] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/local", "local-data")
            try makeSmallTree(at: f.source + "/folder")
            let before = try treeState(f.root.path, .removal)
            let copied = OnceFlag()
            f.fault = { event, _, _ in
                if event == "beforeVolumeCopy" { _ = copied.claim() }
            }
            let cross = swapped
                ? [f.url("source/folder/sub"), f.url("source/folder")]
                : [f.url("source/folder"), f.url("source/folder/sub")]
            let error = await f.error { try await f.move([f.url("same/local")] + cross) }
            XCTAssertFalse(copied.isClaimed, "beforeVolumeCopy must not run (\(swapped))")
            XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("source/folder/sub"))), "\(swapped)")
            XCTAssertFalse(f.history.canUndo, "\(swapped)")
            XCTAssertEqual(try listedNames(atPath: f.target), [], "\(swapped)")
            XCTAssertEqual(try treeState(f.root.path, .removal), before, "\(swapped)")
        }

        // 2(c): without conflict resolver, [source/F, source/alias/x] where alias -> G and both F/sub and G have x.
        // In the first beforeVolumeCopy, switch alias to F/sub. Second requireSeparate must refuse it.
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            XCTAssertEqual(mkdir(f.source + "/F", 0o755), 0)
            XCTAssertEqual(mkdir(f.source + "/F/sub", 0o755), 0)
            try put(f.source + "/F/sub/x", "inside-F")
            XCTAssertEqual(mkdir(f.source + "/G", 0o755), 0)
            try put(f.source + "/G/x", "inside-G")
            let aliasPath = f.source + "/alias"
            XCTAssertEqual(symlink(f.source + "/G", aliasPath), 0)
            let fBefore = try treeState(f.source + "/F")
            let gBefore = try treeState(f.source + "/G")
            let switched = OnceFlag()
            let targetFSub = f.source + "/F/sub"
            f.fault = { event, _, _ in
                guard event == "beforeVolumeCopy", switched.claim() else { return }
                XCTAssertEqual(unlink(aliasPath), 0)
                XCTAssertEqual(symlink(targetFSub, aliasPath), 0)
            }
            let error = await f.error { try await f.move([f.url("source/F"), f.url("source/alias/x")]) }
            XCTAssertTrue(switched.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("source/alias/x"))))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source + "/F"), fBefore)
            XCTAssertEqual(try treeState(f.source + "/G"), gBefore)
        }
    }

    /// Point 3: target and parent through leaf and intermediate symlinks (file & folder), plus mid-copy cancel into symlink target.
    func testVolumeMoveThroughSymlinksAndCancelledCopyCleanup() async throws {
        // Leaf symlinks and intermediate symlinks for both source parent and target
        for isIntermediate in [false, true] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let sourceDir: String
            let targetDir: String
            let sourceLink: String
            let targetLink: String
            if isIntermediate {
                XCTAssertEqual(mkdir(f.source + "/sub", 0o755), 0)
                XCTAssertEqual(mkdir(f.target + "/sub", 0o755), 0)
                sourceLink = f.root.path + "/sourceMid"
                targetLink = f.root.path + "/targetMid"
                XCTAssertEqual(symlink(f.source, sourceLink), 0)
                XCTAssertEqual(symlink(f.target, targetLink), 0)
                sourceDir = sourceLink + "/sub"
                targetDir = targetLink + "/sub"
            } else {
                sourceLink = f.root.path + "/sourceLink"
                targetLink = f.root.path + "/targetLink"
                XCTAssertEqual(symlink(f.source, sourceLink), 0)
                XCTAssertEqual(symlink(f.target, targetLink), 0)
                sourceDir = sourceLink
                targetDir = targetLink
            }
            let realSourceDir = isIntermediate ? f.source + "/sub" : f.source
            let realTargetDir = isIntermediate ? f.target + "/sub" : f.target
            f.extraCrossSources = [sourceDir]
            f.extraCrossTargets = [targetDir]
            try put(realSourceDir + "/file", "via-link")
            try makeSmallTree(at: realSourceDir + "/folder")
            let fileBefore = try treeState(realSourceDir + "/file", .copied)
            let folderBefore = try treeState(realSourceDir + "/folder", .copied)
            let sourceLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink)
            let targetLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: targetLink)

            try await f.move([URL(exactPath: sourceDir + "/file"), URL(exactPath: sourceDir + "/folder")],
                             to: URL(exactPath: targetDir))
            XCTAssertTrue(f.history.canUndo, "\(isIntermediate)")
            XCTAssertEqual(try listedNames(atPath: realSourceDir), [], "\(isIntermediate)")
            XCTAssertEqual(try listedNames(atPath: realTargetDir).sorted(), ["file", "folder"], "\(isIntermediate)")
            XCTAssertEqual(try treeState(realTargetDir + "/file", .copied), fileBefore, "\(isIntermediate)")
            XCTAssertEqual(try treeState(realTargetDir + "/folder", .copied), folderBefore, "\(isIntermediate)")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink), sourceLinkBefore, "\(isIntermediate)")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: targetLink), targetLinkBefore, "\(isIntermediate)")
        }

        // Cancel mid-copy into a target that is a symlink -> incomplete copy is cleanly removed (target empty)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let targetLink = f.root.path + "/targetLink"
            XCTAssertEqual(symlink(f.target, targetLink), 0)
            f.extraCrossTargets = [targetLink]
            let file = f.source + "/large"
            let size = 16 * 1024 * 1024
            let chunk = Data(repeating: 0x4B, count: 1024 * 1024)
            let fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            XCTAssertGreaterThanOrEqual(fd, 0)
            for _ in 0..<16 { chunk.withUnsafeBytes { _ = write(fd, $0.baseAddress, chunk.count) } }
            close(fd)
            let sourceBefore = try treeState(f.source, .contents)
            let control = LocalTransferControl()
            let cancelled = OnceFlag()
            let task = Task {
                try await LocalTransferControl.$current.withValue(control) {
                    try await f.move([f.url("source/large")], to: URL(exactPath: targetLink)) { report in
                        guard let bytes = report.completedBytes, bytes > 0, bytes < Int64(size), cancelled.claim() else { return }
                        control.cancel()
                    }
                }
            }
            let error = await f.error { try await task.value }
            XCTAssertTrue(cancelled.isClaimed)
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source, .contents), sourceBefore)
        }
    }

    /// Point 3: switching symlinks and replacing real folders behind the same symlink in beforeVolumeCopy and afterFinishing.
    func testVolumeMoveSwitchedSymlinksAndReplacedRealFolders() async throws {
        // 1. Switch target symlink or source parent symlink in beforeVolumeCopy and afterFinishing -> clean rollback
        for hookEvent in ["beforeVolumeCopy", "afterFinishing"] {
            for switchesTarget in [true, false] {
                let description = "\(hookEvent) target=\(switchesTarget)"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                let sourceLink = f.root.path + "/sourceLink"
                let targetLink = f.root.path + "/targetLink"
                let otherFolder = f.root.path + "/other"
                XCTAssertEqual(mkdir(otherFolder, 0o755), 0)
                try put(otherFolder + "/foreign", "untouched")
                XCTAssertEqual(symlink(f.source, sourceLink), 0)
                XCTAssertEqual(symlink(f.target, targetLink), 0)
                f.extraCrossSources = [sourceLink]
                f.extraCrossTargets = [targetLink]
                try put(f.source + "/item", "real-data")
                let sourceBefore = try treeState(f.source)
                let foreignBefore = try treeState(otherFolder)
                let switched = OnceFlag()
                let linkToSwitch = switchesTarget ? targetLink : sourceLink
                f.fault = { event, _, _ in
                    guard event == hookEvent, switched.claim() else { return }
                    XCTAssertEqual(unlink(linkToSwitch), 0)
                    XCTAssertEqual(symlink(otherFolder, linkToSwitch), 0)
                }
                let error = await f.error { try await f.move([URL(exactPath: sourceLink + "/item")], to: URL(exactPath: targetLink)) }
                XCTAssertTrue(switched.isClaimed, description)
                XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: linkToSwitch))), description)
                XCTAssertFalse(f.history.canUndo, description)
                XCTAssertEqual(try treeState(f.source), sourceBefore, description)
                XCTAssertEqual(try listedNames(atPath: f.target), [], description)
                XCTAssertEqual(try treeState(otherFolder), foreignBefore, description)
            }
        }

        // 2. Replace real target folder behind the same symlink in beforeVolumeCopy and afterFinishing
        for hookEvent in ["beforeVolumeCopy", "afterFinishing"] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let targetLink = f.root.path + "/targetLink"
            let movedTarget = f.root.path + "/movedTarget"
            XCTAssertEqual(symlink(f.target, targetLink), 0)
            f.extraCrossTargets = [targetLink]
            try put(f.source + "/item", "real-data")
            let sourceBefore = try treeState(f.source)
            let realTarget = f.target
            let replaced = OnceFlag()
            f.fault = { event, _, _ in
                guard event == hookEvent, replaced.claim() else { return }
                XCTAssertEqual(rename(realTarget, movedTarget), 0)
                XCTAssertEqual(mkdir(realTarget, 0o755), 0)
                try put(realTarget + "/foreign", "new-folder")
            }
            let error = await f.error { try await f.move([f.url("source/item")], to: URL(exactPath: targetLink)) }
            XCTAssertTrue(replaced.isClaimed, hookEvent)
            XCTAssertFalse(f.history.canUndo, hookEvent)
            XCTAssertEqual(try treeState(f.source), sourceBefore, hookEvent)
            XCTAssertEqual(try listedNames(atPath: realTarget), ["foreign"], hookEvent)
            XCTAssertEqual(try String(contentsOfFile: realTarget + "/foreign", encoding: .utf8), "new-folder", hookEvent)
            if hookEvent == "afterFinishing" {
                let failure = error as? LocalCopyExecutionFailure
                XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(hookEvent): \(text(error))")
                let expectedReal = URL(exactPath: realTarget + "/item").standardizedFileURL
                let expectedMoved = URL(exactPath: movedTarget + "/item").standardizedFileURL
                XCTAssertTrue(failure?.affectedPaths.contains(expectedReal) == true, text(error))
                XCTAssertTrue(failure?.affectedPaths.contains(expectedMoved) == true, text(error))
                XCTAssertTrue(failure?.uncertainPaths.contains(expectedReal) == true, text(error))
                XCTAssertTrue(failure?.uncertainPaths.contains(expectedMoved) == true, text(error))
            } else {
                XCTAssertNotNil(error, hookEvent)
                XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: realTarget))), hookEvent)
                XCTAssertEqual(try listedNames(atPath: movedTarget), [], hookEvent)
            }
        }

        // 3. Replace real source parent folder behind the same symlink in beforeVolumeCopy and afterFinishing
        for hookEvent in ["beforeVolumeCopy", "afterFinishing"] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let sourceLink = f.root.path + "/sourceLink"
            let movedSource = f.root.path + "/movedSource"
            XCTAssertEqual(symlink(f.source, sourceLink), 0)
            f.extraCrossSources = [sourceLink]
            try put(f.source + "/item", "real-data")
            let realSource = f.source
            let sourceItemBefore = try treeState(realSource + "/item", .copied)
            let replaced = OnceFlag()
            f.fault = { event, _, _ in
                guard event == hookEvent, replaced.claim() else { return }
                XCTAssertEqual(rename(realSource, movedSource), 0)
                XCTAssertEqual(mkdir(realSource, 0o755), 0)
                try put(realSource + "/foreign", "new-source")
            }
            let error = await f.error { try await f.move([URL(exactPath: sourceLink + "/item")]) }
            XCTAssertTrue(replaced.isClaimed, hookEvent)
            XCTAssertFalse(f.history.canUndo, hookEvent)
            XCTAssertEqual(try treeState(movedSource + "/item", .copied), sourceItemBefore, hookEvent)
            XCTAssertEqual(try listedNames(atPath: realSource), ["foreign"], hookEvent)
            if hookEvent == "afterFinishing" {
                let failure = error as? LocalCopyExecutionFailure
                XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(hookEvent): \(text(error))")
                let expectedRealSrc = URL(exactPath: realSource + "/item").standardizedFileURL
                let expectedMovedSrc = URL(exactPath: movedSource + "/item").standardizedFileURL
                XCTAssertTrue(failure?.affectedPaths.contains(expectedRealSrc) == true, text(error))
                XCTAssertTrue(failure?.affectedPaths.contains(expectedMovedSrc) == true, text(error))
                XCTAssertTrue(failure?.uncertainPaths.contains(expectedRealSrc) == true, text(error))
                XCTAssertTrue(failure?.uncertainPaths.contains(expectedMovedSrc) == true, text(error))
            } else {
                XCTAssertNotNil(error, hookEvent)
            }
        }
    }

    /// Point 3: switching symlink before 2nd source (partialUncertain with exact real places), and two paths to same parent.
    func testVolumeMoveSwitchedSymlinkBeforeSecondSourceAndTwoPathsToSameParent() async throws {
        // 1. Switch target symlink before removing 2nd source -> partialUncertain with exact real paths
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let targetLink = f.root.path + "/targetLink"
            let otherTarget = f.root.path + "/otherTarget"
            XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
            XCTAssertEqual(symlink(f.target, targetLink), 0)
            f.extraCrossTargets = [targetLink]
            try put(f.source + "/a", "data-a")
            try put(f.source + "/b", "data-b")
            let bBefore = try treeState(f.source + "/b")
            let switched = OnceFlag()
            f.fault = { event, source, _ in
                guard event == "beforeRemoveSource", source.lastPathComponent == "b", switched.claim() else { return }
                XCTAssertEqual(unlink(targetLink), 0)
                XCTAssertEqual(symlink(otherTarget, targetLink), 0)
            }
            let error = await f.error {
                try await f.move([f.url("source/a"), f.url("source/b")], to: URL(exactPath: targetLink))
            }
            XCTAssertTrue(switched.isClaimed)
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.source), ["b"])
            XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
            XCTAssertTrue(failure?.affectedPaths.contains(URL(exactPath: f.target + "/a").standardizedFileURL) == true, text(error))
            XCTAssertTrue(failure?.affectedPaths.contains(URL(exactPath: f.target + "/b").standardizedFileURL) == true, text(error))
            XCTAssertFalse(failure?.affectedPaths.contains(URL(exactPath: targetLink + "/a").standardizedFileURL) == true, text(error))
        }

        // 2. Two paths to the same parent folder (linkA -> source, linkB -> source); only linkB is switched
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let linkA = f.root.path + "/linkA"
            let linkB = f.root.path + "/linkB"
            let otherSource = f.root.path + "/otherSource"
            XCTAssertEqual(mkdir(otherSource, 0o755), 0)
            XCTAssertEqual(symlink(f.source, linkA), 0)
            XCTAssertEqual(symlink(f.source, linkB), 0)
            f.extraCrossSources = [linkA, linkB]
            try put(f.source + "/a", "data-a")
            try put(f.source + "/b", "data-b")
            let sourceBefore = try treeState(f.source)
            let switched = OnceFlag()
            f.fault = { event, _, _ in
                guard event == "afterFinishing", switched.claim() else { return }
                XCTAssertEqual(unlink(linkB), 0)
                XCTAssertEqual(symlink(otherSource, linkB), 0)
            }
            let error = await f.error {
                try await f.move([URL(exactPath: linkA + "/a"), URL(exactPath: linkB + "/b")])
            }
            XCTAssertTrue(switched.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: linkB))))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source), sourceBefore)
        }
    }

    /// Point 3: identity-bound move refuses a parent replaced by a symlink to the SAME folder in afterFinishing.
    func testVolumeMoveIdentityBoundRefusesParentReplacedBySymlinkInAfterFinishing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "secret")
        let sourceID = try FileObjectIdentity.capture(at: f.url("source/item"))
        let targetID = try FileObjectIdentity.capture(at: f.url("target"))
        let realSource = f.source
        let movedSource = f.root.path + "/movedSource"
        let itemBefore = try treeState(realSource + "/item", .copied)
        let swapped = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "afterFinishing", swapped.claim() else { return }
            XCTAssertEqual(rename(realSource, movedSource), 0)
            XCTAssertEqual(symlink(movedSource, realSource), 0)
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], expectedSourceIdentities: [sourceID], expectedTargetIdentity: targetID)
        }
        XCTAssertTrue(swapped.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source"))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try treeState(movedSource + "/item", .copied), itemBefore)
    }

    /// Point 4, test 1: [same/local, source/remote] with target via symlink switched in beforeVolumeCopy to folder with foreign local.
    /// Without the point 4 fix, rollback moves the foreign item into same/local.
    func testVolumeMoveRollbackNeverMovesForeignItemThroughSwitchedLink() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let targetLink = f.root.path + "/targetLink"
        let otherTarget = f.root.path + "/otherTarget"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/local", "our-local-data")
        try put(f.source + "/remote", "our-remote-data")
        try put(otherTarget + "/local", "FOREIGN-DATA")
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let foreignBefore = try treeState(otherTarget)
        let remoteBefore = try treeState(f.source)
        let switched = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", switched.claim() else { return }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/remote")], to: URL(exactPath: targetLink))
        }
        XCTAssertTrue(switched.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: targetLink))))
        XCTAssertFalse(f.history.canUndo)
        // Foreign item must be completely untouched, and our local must be back with the exact same identity!
        XCTAssertEqual(try treeState(otherTarget), foreignBefore)
        XCTAssertEqual(try String(contentsOfFile: f.same + "/local", encoding: .utf8), "our-local-data")
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("same/local")), localID)
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try treeState(f.source), remoteBefore)
    }

    /// Point 4, test 2: [sameLink/local, source/remote] where sameLink is switched in beforeVolumeCopy -> nothing moved, real place reported.
    func testVolumeMoveRollbackReportsRealPlaceWhenSourceParentLinkSwitched() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let sameLink = f.root.path + "/sameLink"
        let otherSame = f.root.path + "/otherSame"
        XCTAssertEqual(mkdir(otherSame, 0o755), 0)
        XCTAssertEqual(symlink(f.same, sameLink), 0)
        try put(f.same + "/local", "our-local-data")
        try put(f.source + "/remote", "our-remote-data")
        let remoteBefore = try treeState(f.source)
        let switched = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", switched.claim() else { return }
            XCTAssertEqual(unlink(sameLink), 0)
            XCTAssertEqual(symlink(otherSame, sameLink), 0)
            throw Injected()
        }
        let error = await f.error {
            try await f.move([URL(exactPath: sameLink + "/local"), f.url("source/remote")])
        }
        XCTAssertTrue(switched.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: otherSame), [])
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try String(contentsOfFile: f.target + "/local", encoding: .utf8), "our-local-data")
        XCTAssertTrue(failure?.affectedPaths.contains(URL(exactPath: f.target + "/local").standardizedFileURL) == true, text(error))
        XCTAssertEqual(try treeState(f.source), remoteBefore)
    }

    /// Point 5 (updated for G2c-1): EXDEV from Replace is an error (nothing copied, empty H disappears); Keep Both across volumes and mixed same-volume Replace + copy have Undo.
    func testVolumeMoveSplitConditionsReplaceKeepBothEXDEVAndNoUndo() async throws {
        // 1. EXDEV from Replace and from exchanging the prepared copy -> moveFailed(source, EXDEV), everything is back
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "source-data")
            try put(f.target + "/item", "occupied-data")
            let before = try treeState(f.root.path, .removal)
            f.swapHook = { _, _ in EXDEV }
            let error = await f.error {
                try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), EXDEV)))
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], "Empty hidden H must disappear")
            XCTAssertEqual(try treeState(f.root.path, .removal), before)
        }

        // 2. EXDEV from Keep Both -> verified copy under the new name, the original stays, has Undo
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "source-data")
            try put(f.target + "/item", "occupied-data")
            let moved = try treeState(f.source + "/item", .copied)
            let occupied = try treeState(f.target + "/item")
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
            XCTAssertTrue(f.history.canUndo)
            XCTAssertEqual(f.results.map(\.outcome), [.keptBoth])
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["item", "item (2)"])
            XCTAssertEqual(try treeState(f.target + "/item"), occupied)
            XCTAssertEqual(try treeState(f.target + "/item (2)", .copied), moved)
        }

        // 3. Mixed batch with same-volume Replace + cross-volume copy -> succeeds and has Undo
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.useIsolatedTrash = true
            try put(f.same + "/replaced", "new-same")
            try put(f.target + "/replaced", "old-same")
            try put(f.source + "/remote", "remote-data")
            let newBefore = try treeState(f.same + "/replaced", .copied)
            let remoteBefore = try treeState(f.source + "/remote", .copied)
            try await f.move([f.url("same/replaced"), f.url("source/remote")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            XCTAssertTrue(f.history.canUndo, "A batch with same-volume Replace and a copied item has Undo in G2c-1")
            XCTAssertEqual(try listedNames(atPath: f.same), [])
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["remote", "replaced"])
            XCTAssertEqual(try treeState(f.target + "/replaced", .copied), newBefore)
            XCTAssertEqual(try treeState(f.target + "/remote", .copied), remoteBefore)
            XCTAssertEqual(try listedNames(atPath: f.trash), ["replaced"])
        }
    }

    // MARK: Helpers

    private func fixtureRoot() throws -> URL {
        let root = URL(exactPath: physicalPath(fixtureParent.appendingPathComponent("RCVolumeMove-\(UUID())")))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(root) }
        return root
    }

    /// Strips only a leading `/private/var/` to `/var/` so path comparisons do not depend on
    /// Foundation's `standardizedFileURL` behavior for existing vs deleted paths.
    private func plain(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? "/var/" + path.dropFirst("/private/var/".count) : path
    }

    private func plain(_ url: URL) -> String { plain(url.path) }

    private func plainMessage(_ text: String) -> String {
        text.replacingOccurrences(of: "/private/var/", with: "/var/")
    }

    /// Fifth Audit point 2: replacing the target folder during the copy reports both original and F_GETPATH places.
    func testVolumeMoveTargetFolderReplacedDuringCopyReportsBothPlaces() async throws {
        for isFolder in [false, true] {
            let label = isFolder ? "folder" : "file"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let movedTarget = f.root.path + "/movedTarget"
            let realTarget = f.target
            if isFolder {
                XCTAssertEqual(mkdir(f.source + "/item", 0o755), 0, label)
                let chunk = Data(repeating: 0x41, count: 1_024 * 1_024)
                try chunk.write(to: URL(exactPath: f.source + "/item/a"))
                try chunk.write(to: URL(exactPath: f.source + "/item/b"))
            } else {
                let data = Data(repeating: 0x5A, count: 16 * 1_024 * 1_024)
                try data.write(to: URL(exactPath: f.source + "/item"))
            }
            let sourceBefore = try treeState(f.source)
            let replaced = OnceFlag()
            let error = await f.error {
                try await f.move([f.url("source/item")]) { report in
                    guard let completed = report.completedBytes, let total = report.totalBytes,
                          completed > 0, completed < total, replaced.claim() else { return }
                    XCTAssertEqual(rename(realTarget, movedTarget), 0, label)
                    XCTAssertEqual(mkdir(realTarget, 0o755), 0, label)
                    do { try put(realTarget + "/foreign", "foreign-data") } catch { XCTFail("\(label): \(error)") }
                }
            }
            XCTAssertTrue(replaced.isClaimed, label)
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, "\(label): \(text(error))")
            XCTAssertFalse(f.history.canUndo, label)
            let expectedPlaces = [plain(realTarget + "/item"), plain(movedTarget + "/item")]
            XCTAssertEqual(failure?.affectedPaths.map(plain), expectedPlaces, "\(label): \(text(error))")
            XCTAssertEqual(failure?.uncertainPaths.map(plain), expectedPlaces, "\(label): \(text(error))")
            XCTAssertEqual(try treeState(f.source), sourceBefore, label)
            XCTAssertEqual(try listedNames(atPath: realTarget), ["foreign"], label)
            XCTAssertEqual(try String(contentsOfFile: realTarget + "/foreign", encoding: .utf8), "foreign-data", label)
            XCTAssertEqual(try listedNames(atPath: movedTarget), ["item"], label)
        }
    }

    /// Fifth Audit point 3 (D3): middle symlink switched so held folder's stored URL points to a new folder.
    /// Without point 2's `requireCurrent()`, `b` is written into the foreign `A/t`.
    func testVolumeMoveMiddleSymlinkSwitchRefusesWriteIntoNewFolder() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let folderA = f.root.path + "/A"
        let folderB = f.root.path + "/B"
        let mid = f.root.path + "/mid"
        XCTAssertEqual(mkdir(folderA, 0o755), 0)
        XCTAssertEqual(mkdir(folderB, 0o755), 0)
        XCTAssertEqual(mkdir(folderA + "/t", 0o755), 0)
        XCTAssertEqual(symlink(folderA, mid), 0)
        f.extraCrossTargets = [mid, folderA, folderB]
        try put(f.source + "/a", "data-a")
        try put(f.source + "/b", "data-b")
        let sourceBefore = try treeState(f.source)
        let switched = OnceFlag()
        f.fault = { event, source, _ in
            guard event == "beforeMove", source.lastPathComponent == "b", switched.claim() else { return }
            XCTAssertEqual(rename(folderA + "/t", folderB + "/t"), 0)
            XCTAssertEqual(unlink(mid), 0)
            XCTAssertEqual(symlink(folderB, mid), 0)
            XCTAssertEqual(mkdir(folderA + "/t", 0o755), 0)
            try put(folderA + "/t/foreign", "foreign-data")
        }
        let error = await f.error {
            try await f.move([f.url("source/a"), f.url("source/b")], to: URL(exactPath: mid + "/t"))
        }
        XCTAssertTrue(switched.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: folderA + "/t"), ["foreign"])
        XCTAssertEqual(try String(contentsOfFile: folderA + "/t/foreign", encoding: .utf8), "foreign-data")
        XCTAssertEqual(try listedNames(atPath: folderB + "/t"), ["a"])
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(
            failure?.affectedPaths.map(plain),
            [plain(folderA + "/t/a"), plain(folderB + "/t/a"), plain(f.source + "/a")],
            text(error)
        )
        XCTAssertEqual(
            failure?.uncertainPaths.map(plain),
            [plain(folderA + "/t/a"), plain(folderB + "/t/a")],
            text(error)
        )
    }

    /// Fifth Audit point 6 (variant 1 — symlink): switching target link in `beforeMove` of first EXDEV item.
    /// Without 6(a), rollback moves the foreign `local` into `same/local`.
    func testVolumeMoveEarlyEXDEVTargetLinkSwitchRollsBackSafely() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let targetLink = f.root.path + "/targetLink"
        let otherTarget = f.root.path + "/otherTarget"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/local", "our-local")
        try put(f.source + "/remote", "our-remote")
        try put(otherTarget + "/local", "FOREIGN-LOCAL")
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let foreignBefore = try treeState(otherTarget)
        let sourceBefore = try treeState(f.source)
        let switched = OnceFlag()
        f.fault = { event, source, _ in
            guard event == "beforeMove", source.lastPathComponent == "remote", switched.claim() else { return }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/remote")], to: URL(exactPath: targetLink))
        }
        XCTAssertTrue(switched.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: targetLink))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(otherTarget), foreignBefore)
        XCTAssertEqual(try String(contentsOfFile: f.same + "/local", encoding: .utf8), "our-local")
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("same/local")), localID)
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Fifth Audit point 6 (variant 2 — folder without symlink): replacing target folder in `beforeMove` of first EXDEV item.
    /// Without 6(a), rollback moves foreign `local`; without 6(b), `movedTarget/local` is missing from `affectedPaths`.
    func testVolumeMoveEarlyEXDEVTargetFolderReplacedReportsAllPlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let realTarget = f.target
        let movedTarget = f.root.path + "/movedTarget"
        try put(f.same + "/local", "our-local")
        try put(f.source + "/remote", "our-remote")
        let sourceBefore = try treeState(f.source)
        let replaced = OnceFlag()
        f.fault = { event, source, _ in
            guard event == "beforeMove", source.lastPathComponent == "remote", replaced.claim() else { return }
            XCTAssertEqual(rename(realTarget, movedTarget), 0)
            XCTAssertEqual(mkdir(realTarget, 0o755), 0)
            try put(realTarget + "/local", "FOREIGN-LOCAL")
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/remote")])
        }
        XCTAssertTrue(replaced.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try String(contentsOfFile: realTarget + "/local", encoding: .utf8), "FOREIGN-LOCAL")
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try String(contentsOfFile: movedTarget + "/local", encoding: .utf8), "our-local")
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        let expected = Set([plain(realTarget + "/local"), plain(movedTarget + "/local"), plain(f.same + "/local")])
        XCTAssertEqual(failure?.affectedPaths.count, 3, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expected, text(error))
        XCTAssertEqual(failure?.uncertainPaths.count, 3, text(error))
        XCTAssertEqual(Set(failure?.uncertainPaths.map(plain) ?? []), expected, text(error))
    }

    /// Fifth Audit point 7 (i): plain renamed item replaced in `afterMove` with resolver (no fixed identities).
    /// Without `renamedIdentity`, rollback moves the foreign item into `same`.
    func testVolumeMoveRenamedItemReplacedInAfterMoveWithResolverNeverMovesForeign() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let stashed = f.root.path + "/stashed"
        XCTAssertEqual(mkdir(stashed, 0o755), 0)
        try put(f.same + "/local", "our-local")
        try put(f.source + "/remote", "our-remote")
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let sourceBefore = try treeState(f.source)
        let realTarget = f.target
        let replaced = OnceFlag()
        let copiedHook = OnceFlag()
        f.fault = { event, source, _ in
            if event == "afterMove", source.lastPathComponent == "local", replaced.claim() {
                XCTAssertEqual(rename(realTarget + "/local", stashed + "/local"), 0)
                try put(realTarget + "/local", "FOREIGN-LOCAL")
            } else if event == "beforeVolumeCopy", copiedHook.claim() {
                throw Injected()
            }
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/remote")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(replaced.isClaimed)
        XCTAssertTrue(copiedHook.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try String(contentsOfFile: realTarget + "/local", encoding: .utf8), "FOREIGN-LOCAL")
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try String(contentsOfFile: stashed + "/local", encoding: .utf8), "our-local")
        XCTAssertEqual(try FileObjectIdentity.capture(at: URL(exactPath: stashed + "/local")), localID)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        let expected = Set([plain(realTarget + "/local"), plain(f.same + "/local")])
        XCTAssertEqual(failure?.affectedPaths.count, 2, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expected, text(error))
    }

    /// Fifth Audit point 7 (ii): plain renamed item replaced in `afterMove` with fixed identities.
    /// Without `renamedIdentity`, rollback moves the foreign item into `same`.
    func testVolumeMoveRenamedItemReplacedInAfterMoveIdentityBoundNeverMovesForeign() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let stashed = f.root.path + "/stashed"
        XCTAssertEqual(mkdir(stashed, 0o755), 0)
        try put(f.source + "/remote", "our-remote")
        try put(f.same + "/local", "our-local")
        let remoteID = try FileObjectIdentity.capture(at: f.url("source/remote"))
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let targetID = try FileObjectIdentity.capture(at: f.url("target"))
        let sourceBefore = try treeState(f.source)
        let realTarget = f.target
        let replaced = OnceFlag()
        f.fault = { event, source, _ in
            guard event == "afterMove", source.lastPathComponent == "local", replaced.claim() else { return }
            XCTAssertEqual(rename(realTarget + "/local", stashed + "/local"), 0)
            try put(realTarget + "/local", "FOREIGN-LOCAL")
        }
        let error = await f.error {
            try await f.move([f.url("source/remote"), f.url("same/local")],
                             expectedSourceIdentities: [remoteID, localID],
                             expectedTargetIdentity: targetID)
        }
        XCTAssertTrue(replaced.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try String(contentsOfFile: realTarget + "/local", encoding: .utf8), "FOREIGN-LOCAL")
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try String(contentsOfFile: stashed + "/local", encoding: .utf8), "our-local")
        XCTAssertEqual(try FileObjectIdentity.capture(at: URL(exactPath: stashed + "/local")), localID)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        let expected = Set([plain(realTarget + "/local"), plain(f.same + "/local")])
        XCTAssertEqual(failure?.affectedPaths.count, 2, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expected, text(error))
    }

    /// Fifth Audit point 8 (i): Replace `same/x` over `targetLink/x`, then switch `targetLink` in `beforeVolumeCopy`.
    /// Must roll back through held target's `Directory.url` with exact identities and no leftover hidden folder.
    func testVolumeMoveReplaceRollsBackThroughHeldTargetWhenLinkSwitched() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let targetLink = f.root.path + "/targetLink"
        let otherTarget = f.root.path + "/otherTarget"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/x", "same-x")
        try put(f.target + "/x", "target-x")
        try put(f.source + "/remote", "our-remote")
        try put(otherTarget + "/x", "FOREIGN-X")
        let sameXID = try FileObjectIdentity.capture(at: f.url("same/x"))
        let targetXID = try FileObjectIdentity.capture(at: f.url("target/x"))
        let foreignBefore = try treeState(otherTarget)
        let sourceBefore = try treeState(f.source)
        let switched = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", switched.claim() else { return }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
        }
        let error = await f.error {
            try await f.move([f.url("same/x"), f.url("source/remote")], to: URL(exactPath: targetLink),
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(switched.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: targetLink))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try String(contentsOfFile: f.same + "/x", encoding: .utf8), "same-x")
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("same/x")), sameXID)
        XCTAssertEqual(try listedNames(atPath: f.target), ["x"])
        XCTAssertEqual(try String(contentsOfFile: f.target + "/x", encoding: .utf8), "target-x")
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("target/x")), targetXID)
        XCTAssertEqual(try treeState(otherTarget), foreignBefore)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Fifth Audit point 8 (ii): Replace `same/x` over `target/x` (no symlink), then replace `target` folder in `beforeVolumeCopy`.
    /// Nothing is moved; reports `x` and `H/x` in both `target` and `movedTarget`, all uncertain.
    func testVolumeMoveReplaceReportsAllPlacesWhenTargetFolderReplaced() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let realTarget = f.target
        let movedTarget = f.root.path + "/movedTarget"
        try put(f.same + "/x", "same-x")
        try put(f.target + "/x", "target-x")
        try put(f.source + "/remote", "our-remote")
        let sourceBefore = try treeState(f.source)
        let replaced = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", replaced.claim() else { return }
            XCTAssertEqual(rename(realTarget, movedTarget), 0)
            XCTAssertEqual(mkdir(realTarget, 0o755), 0)
            try put(realTarget + "/x", "FOREIGN-X")
        }
        let error = await f.error {
            try await f.move([f.url("same/x"), f.url("source/remote")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(replaced.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try String(contentsOfFile: realTarget + "/x", encoding: .utf8), "FOREIGN-X")
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try String(contentsOfFile: movedTarget + "/x", encoding: .utf8), "same-x")
        let movedEntries = try listedNames(atPath: movedTarget)
        let hiddenName = try XCTUnwrap(movedEntries.first { $0 != "x" }, "Expected hidden folder in \(movedEntries)")
        XCTAssertEqual(try String(contentsOfFile: movedTarget + "/" + hiddenName + "/x", encoding: .utf8), "target-x")
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        let expected = Set([
            plain(realTarget + "/x"),
            plain(movedTarget + "/x"),
            plain(realTarget + "/" + hiddenName + "/x"),
            plain(movedTarget + "/" + hiddenName + "/x")
        ])
        XCTAssertEqual(failure?.affectedPaths.count, 4, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expected, text(error))
        XCTAssertEqual(failure?.uncertainPaths.count, 4, text(error))
        XCTAssertEqual(Set(failure?.uncertainPaths.map(plain) ?? []), expected, text(error))
    }

    /// Fifth Audit point 8 (iii): Replace `same/x` over `targetLink/x`, then `source/a` and `source/b` with isolated Trash;
    /// switch `targetLink` in `beforeRemoveSource` for `b`. Must report real `target/x`, `target/a`, `target/b`, `trash/x`, none uncertain.
    func testVolumeMoveReplacePartialRemovalReportsRealTargetAndTrashPlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let targetLink = f.root.path + "/targetLink"
        let otherTarget = f.root.path + "/otherTarget"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/x", "same-x")
        try put(f.target + "/x", "target-x")
        try put(f.source + "/a", "data-a")
        try put(f.source + "/b", "data-b")
        try put(otherTarget + "/x", "FOREIGN-X")
        let bBefore = try treeState(f.source + "/b")
        let foreignBefore = try treeState(otherTarget)
        let switched = OnceFlag()
        f.fault = { event, source, _ in
            guard event == "beforeRemoveSource", source.lastPathComponent == "b", switched.claim() else { return }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
        }
        let error = await f.error {
            try await f.move([f.url("same/x"), f.url("source/a"), f.url("source/b")], to: URL(exactPath: targetLink),
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(switched.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
        XCTAssertFalse(f.history.canUndo)
        let expected = Set([
            plain(f.target + "/x"),
            plain(f.target + "/a"),
            plain(f.target + "/b"),
            plain(f.trash + "/x")
        ])
        XCTAssertEqual(failure?.affectedPaths.count, 4, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expected, text(error))
        XCTAssertEqual(failure?.uncertainPaths.map(plain), [], text(error))
        XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
        XCTAssertEqual(try treeState(otherTarget), foreignBefore)
    }

    /// Fifth Audit point 9: when source removal stops at the 2nd source and a later source's parent folder moved,
    /// both original and moved paths of the later source must be reported as uncertain.
    func testVolumeMovePartialRemovalReportsMovedRemainingSourcePlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let other = f.root.path + "/other"
        let otherMoved = f.root.path + "/otherMoved"
        XCTAssertEqual(mkdir(other, 0o755), 0)
        f.extraCrossSources = [other]
        try put(f.source + "/a", "data-a")
        try put(f.source + "/b", "data-b")
        try put(other + "/c", "data-c")
        let bBefore = try treeState(f.source + "/b")
        let cBefore = try treeState(other + "/c", .copied)
        f.removeHook = { step, _, _, _ in
            guard step == 2 else { return nil }
            XCTAssertEqual(rename(other, otherMoved), 0)
            return EIO
        }
        let error = await f.error {
            try await f.move([f.url("source/a"), f.url("source/b"), URL(exactPath: other + "/c")])
        }
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(f.removeLog.steps.count, 2, "\(f.removeLog.steps)")
        XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
        XCTAssertEqual(try treeState(otherMoved + "/c", .copied), cBefore)
        let expectedAffected = Set([
            plain(f.target + "/a"),
            plain(f.target + "/b"),
            plain(f.target + "/c"),
            plain(other + "/c"),
            plain(otherMoved + "/c")
        ])
        let expectedUncertain = Set([plain(other + "/c"), plain(otherMoved + "/c")])
        XCTAssertEqual(failure?.affectedPaths.count, 5, text(error))
        XCTAssertEqual(Set(failure?.affectedPaths.map(plain) ?? []), expectedAffected, text(error))
        XCTAssertEqual(failure?.uncertainPaths.count, 2, text(error))
        XCTAssertEqual(Set(failure?.uncertainPaths.map(plain) ?? []), expectedUncertain, text(error))
    }

    // MARK: Occupied destination between volumes (G2b-1)

    private func assertPlaces(
        _ failure: LocalCopyExecutionFailure?,
        affected: [String],
        uncertain: [String],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actualAffected = failure?.affectedPaths.map(plain) ?? []
        let expectedAffected = affected.map(plain)
        XCTAssertEqual(actualAffected.count, expectedAffected.count, "affected count: \(message)", file: file, line: line)
        XCTAssertEqual(Set(actualAffected), Set(expectedAffected), "affected set: \(message)", file: file, line: line)
        let actualUncertain = failure?.uncertainPaths.map(plain) ?? []
        let expectedUncertain = uncertain.map(plain)
        XCTAssertEqual(actualUncertain.count, expectedUncertain.count, "uncertain count: \(message)", file: file, line: line)
        XCTAssertEqual(Set(actualUncertain), Set(expectedUncertain), "uncertain set: \(message)", file: file, line: line)
    }

    /// Seventh Audit point 6 (K1): file, empty file, folder (`makeSmallTree`), and broken symlink over an occupied file,
    /// both with and without fixed identities, for Skip, Cancel, and Keep Both.
    /// A link with fixed identities is refused before any question (eighth Audit point 2).
    func testVolumeMoveOccupiedSkipCancelKeepBothKinds() async throws {
        let kinds = ["file", "empty", "folder", "link"]
        let choices: [CopyConflictChoice] = [.skip, .cancel, .keepBoth]
        for kind in kinds {
            for identityBound in [false, true] {
                for choice in choices {
                    let label = "\(kind) identityBound=\(identityBound) \(choice)"
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    switch kind {
                    case "file":
                        try put(f.source + "/item", "source-data")
                        XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                    case "empty":
                        try put(f.source + "/item", "")
                    case "folder":
                        try makeSmallTree(at: f.source + "/item")
                    default:
                        XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0, label)
                    }
                    try put(f.target + "/item", "occupied-data")
                    let rootBefore = try treeState(f.root.path)
                    let sourceCopied = try treeState(f.source + "/item", .copied)
                    let occupiedBefore = try treeState(f.target + "/item")
                    let expectedSources: [FileObjectIdentity]? = identityBound
                        ? [try FileObjectIdentity.capture(at: f.url("source/item"))] : nil
                    let expectedTarget: FileObjectIdentity? = identityBound
                        ? try FileObjectIdentity.capture(at: f.url("target")) : nil

                    if kind == "link" && identityBound {
                        let asks = StepLog()
                        let error = await f.error {
                            try await f.move([f.url("source/item")],
                                             expectedSourceIdentities: expectedSources,
                                             expectedTargetIdentity: expectedTarget,
                                             resolveConflict: { source, destination in
                                                 asks.add(source.lastPathComponent, destination.lastPathComponent)
                                                 return CopyConflictDecision(choice: choice)
                                             })
                        }
                        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), label)
                        XCTAssertEqual(asks.steps.count, 0, label)
                        XCTAssertFalse(f.history.canUndo, label)
                        XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                    } else if choice == .cancel {
                        let error = await f.error {
                            try await f.move([f.url("source/item")],
                                             expectedSourceIdentities: expectedSources,
                                             expectedTargetIdentity: expectedTarget,
                                             resolveConflict: { _, _ in CopyConflictDecision(choice: .cancel) })
                        }
                        XCTAssertTrue(error is CancellationError, "\(label): \(text(error))")
                        XCTAssertFalse(f.history.canUndo, label)
                        XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                    } else if choice == .skip {
                        try await f.move([f.url("source/item")],
                                         expectedSourceIdentities: expectedSources,
                                         expectedTargetIdentity: expectedTarget,
                                         resolveConflict: { _, _ in CopyConflictDecision(choice: .skip) })
                        XCTAssertFalse(f.history.canUndo, label)
                        XCTAssertEqual(f.results.map(\.outcome), [.skipped], label)
                        XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                    } else {
                        try await f.move([f.url("source/item")],
                                         expectedSourceIdentities: expectedSources,
                                         expectedTargetIdentity: expectedTarget,
                                         resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
                        XCTAssertTrue(f.history.canUndo, label)
                        XCTAssertEqual(f.results.map(\.outcome), [.keptBoth], label)
                        XCTAssertEqual(try listedNames(atPath: f.source), [], label)
                        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["item", "item (2)"], label)
                        XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore, label)
                        XCTAssertEqual(try treeState(f.target + "/item (2)", .copied), sourceCopied, label)
                        XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                    }
                }
            }
        }
    }

    /// Seventh Audit points 6 and 8 (K2): `[same/a, source/b, source/c]` and `[source/a, same/b]`, all destinations occupied,
    /// with apply-to-remaining: one question, exact `results`, Skip leaves unchanged, Keep Both preserves originals and `same` identity,
    /// Replace moves originals to isolated Trash and preserves `same` identity.
    func testVolumeMoveOccupiedApplyToAllMixedBatches() async throws {
        let batches: [(label: String, items: [(folder: String, name: String)])] = [
            ("same-first", [("same", "a"), ("source", "b"), ("source", "c")]),
            ("source-first", [("source", "a"), ("same", "b")])
        ]
        for batch in batches {
            for choice in [CopyConflictChoice.skip, .keepBoth, .replace] {
                let label = "\(batch.label) \(choice)"
                do {
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    f.useIsolatedTrash = choice == .replace
                    var sourceCopied: [String: [String: String]] = [:]
                    var occupiedBefore: [String: [String: String]] = [:]
                    var occupiedRemoval: [String: [String: String]] = [:]
                    var sameIdentities: [String: FileObjectIdentity] = [:]
                    for item in batch.items {
                        let srcPath = f.root.path + "/" + item.folder + "/" + item.name
                        try put(srcPath, "src-\(item.folder)-\(item.name)")
                        try put(f.target + "/" + item.name, "occ-\(item.name)")
                        sourceCopied[item.name] = try treeState(srcPath, .copied)
                        occupiedBefore[item.name] = try treeState(f.target + "/" + item.name)
                        occupiedRemoval[item.name] = try treeState(f.target + "/" + item.name, .removal)
                        if item.folder == "same" {
                            sameIdentities[item.name] = try FileObjectIdentity.capture(at: URL(exactPath: srcPath))
                        }
                    }
                    let rootBefore = try treeState(f.root.path)
                    let asks = StepLog()
                    let sources = batch.items.map { f.url("\($0.folder)/\($0.name)") }
                    try await f.move(sources, resolveConflict: { src, dst in
                        asks.add(src.lastPathComponent, dst.lastPathComponent)
                        return CopyConflictDecision(choice: choice, applyToRemaining: true)
                    })
                    XCTAssertEqual(asks.steps.count, 1, label)
                    XCTAssertEqual(f.history.canUndo, choice != .skip, label)
                    if choice == .skip {
                        XCTAssertEqual(f.results.map(\.outcome), Array(repeating: .skipped, count: batch.items.count), label)
                        XCTAssertEqual(f.results.map { plain($0.source) }, sources.map(plain), label)
                        XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                    } else if choice == .keepBoth {
                        XCTAssertEqual(f.results.map(\.outcome), Array(repeating: .keptBoth, count: batch.items.count), label)
                        XCTAssertEqual(f.results.map { plain($0.source) }, sources.map(plain), label)
                        XCTAssertEqual(f.results.map { $0.destination.lastPathComponent },
                                       batch.items.map { "\($0.name) (2)" }, label)
                        XCTAssertEqual(try listedNames(atPath: f.same), [], label)
                        XCTAssertEqual(try listedNames(atPath: f.source), [], label)
                        let expectedTargetNames = batch.items.flatMap { [$0.name, "\($0.name) (2)"] }.sorted()
                        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), expectedTargetNames, label)
                        for item in batch.items {
                            XCTAssertEqual(try treeState(f.target + "/" + item.name), occupiedBefore[item.name], "\(label) \(item.name)")
                            XCTAssertEqual(try treeState(f.target + "/" + item.name + " (2)", .copied),
                                           sourceCopied[item.name], "\(label) \(item.name) (2)")
                            if let expectedID = sameIdentities[item.name] {
                                XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("target/\(item.name) (2)")),
                                               expectedID, "\(label) same identity \(item.name)")
                            }
                        }
                    } else {
                        XCTAssertEqual(f.results.map(\.outcome), Array(repeating: .replaced, count: batch.items.count), label)
                        XCTAssertEqual(f.results.map { plain($0.source) }, sources.map(plain), label)
                        XCTAssertEqual(f.results.map { $0.destination.lastPathComponent },
                                       batch.items.map(\.name), label)
                        XCTAssertEqual(try listedNames(atPath: f.same), [], label)
                        XCTAssertEqual(try listedNames(atPath: f.source), [], label)
                        let expectedNames = batch.items.map(\.name).sorted()
                        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), expectedNames, label)
                        XCTAssertEqual(try listedNames(atPath: f.trash).sorted(), expectedNames, label)
                        for item in batch.items {
                            XCTAssertEqual(try treeState(f.target + "/" + item.name, .copied),
                                           sourceCopied[item.name], "\(label) target \(item.name)")
                            XCTAssertEqual(try treeState(f.trash + "/" + item.name, .removal),
                                           occupiedRemoval[item.name], "\(label) trash \(item.name)")
                            if let expectedID = sameIdentities[item.name] {
                                XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("target/\(item.name)")),
                                               expectedID, "\(label) same identity \(item.name)")
                            }
                        }
                    }
                } catch {
                    XCTFail("\(label): \(text(error))")
                }
            }
        }
    }

    /// Seventh Audit point 6 (K3a): Keep Both `[same/local, source/item]` where `beforeVolumeCopy` throws `Injected` -> all back.
    func testVolumeMoveKeepBothBeforeVolumeCopyErrorRollsBack() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/local", "local-data")
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "occupied-data")
        let before = try treeState(f.root.path, .removal)
        let hooked = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", hooked.claim() else { return }
            throw Injected()
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/item")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertTrue(error is Injected, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.root.path, .removal), before)
    }

    /// Seventh Audit point 6 (K3b): Keep Both `[same/local, source/item]` where a non-empty folder appears at `target/item (2)`
    /// in `beforeVolumeCopy` -> `destinationExists(target/item (2))`, foreign folder and source unchanged, `local` back.
    func testVolumeMoveKeepBothOccupiedNewNameRefusesAndRollsBack() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/local", "local-data")
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "occupied-data")
        let localBefore = try treeState(f.same + "/local", .removal)
        let sourceBefore = try treeState(f.source)
        let occupiedBefore = try treeState(f.target + "/item")
        let targetDir = f.target
        let hooked = OnceFlag()
        let foreignState = StateLog()
        f.fault = { event, _, _ in
            guard event == "beforeVolumeCopy", hooked.claim() else { return }
            let blocker = targetDir + "/item (2)"
            XCTAssertEqual(mkdir(blocker, 0o755), 0)
            try put(blocker + "/foreign", "foreign-data")
            foreignState.set(try treeState(blocker))
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/item")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.destinationExists(f.url("target/item (2)"))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.target + "/item (2)"), foreignState.value)
        XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try treeState(f.same + "/local", .removal), localBefore)
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["item", "item (2)"])
    }

    /// Seventh Audit point 6 (K3c): Keep Both `[same/local, source/item]` cancelled in `beforeFinishing` -> `CancellationError`, all back.
    func testVolumeMoveKeepBothCancelledBeforeFinishingRollsBack() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/local", "local-data")
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "occupied-data")
        let before = try treeState(f.root.path, .removal)
        let hooked = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "beforeFinishing", hooked.claim() else { return }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/item")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertTrue(error is CancellationError, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.root.path, .removal), before)
    }

    /// Seventh Audit point 6 (K3d): Keep Both `[source/a, source/b]` both occupied, second `remove` returns `EIO` ->
    /// `.partialUncertain`, `{target/a (2), target/b (2)}`, uncertain empty, `a` removed, `b` and originals unchanged.
    func testVolumeMoveKeepBothPartialRemovalReportsKeptBothPlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/a", "source-a")
        try put(f.source + "/b", "source-b")
        try put(f.target + "/a", "occupied-a")
        try put(f.target + "/b", "occupied-b")
        let aCopied = try treeState(f.source + "/a", .copied)
        let bCopied = try treeState(f.source + "/b", .copied)
        let bBefore = try treeState(f.source + "/b")
        let targetABefore = try treeState(f.target + "/a")
        let targetBBefore = try treeState(f.target + "/b")
        let failed = OnceFlag()
        f.removeHook = { step, _, _, _ in
            guard step == 2, failed.claim() else { return nil }
            return EIO
        }
        let error = await f.error {
            try await f.move([f.url("source/a"), f.url("source/b")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth, applyToRemaining: true) })
        }
        XCTAssertTrue(failed.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
        XCTAssertFalse(f.history.canUndo)
        assertPlaces(failure, affected: [f.target + "/a (2)", f.target + "/b (2)"], uncertain: [], text(error))
        XCTAssertEqual(try listedNames(atPath: f.source), ["b"])
        XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
        XCTAssertEqual(try treeState(f.target + "/a"), targetABefore)
        XCTAssertEqual(try treeState(f.target + "/b"), targetBBefore)
        XCTAssertEqual(try treeState(f.target + "/a (2)", .copied), aCopied)
        XCTAssertEqual(try treeState(f.target + "/b (2)", .copied), bCopied)
    }

    /// Seventh Audit point 6 (K3e): Keep Both `[source/F, source/F/x]` with occupied `target/F` ->
    /// `unsafeDestination(source/F/x)` without `beforeVolumeCopy`, root unchanged.
    func testVolumeMoveKeepBothOverlappingSourcesRefusedBeforeCopy() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        XCTAssertEqual(mkdir(f.source + "/F", 0o755), 0)
        try put(f.source + "/F/x", "nested-x")
        try put(f.target + "/F", "occupied-F")
        let before = try treeState(f.root.path)
        let copyStarted = OnceFlag()
        f.fault = { event, _, _ in
            if event == "beforeVolumeCopy" { _ = copyStarted.claim() }
        }
        let error = await f.error {
            try await f.move([f.url("source/F"), f.url("source/F/x")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertFalse(copyStarted.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("source/F/x"))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(f.root.path), before)
    }

    /// Seventh Audit point 6 (K3f): Keep Both `[source/item]`, exclusive rename hook for `item (2)` overwrites `target/item`
    /// and returns `nil` -> `itemChangedSinceOperation(target/item)` without `beforeVolumeCopy`, change stays, source unchanged.
    func testVolumeMoveKeepBothOriginalChangedDuringRenameRefused() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "occupied-data")
        let sourceBefore = try treeState(f.source)
        let targetItem = f.target + "/item"
        let hooked = OnceFlag()
        let copyStarted = OnceFlag()
        let changedState = StateLog()
        f.renameExclusivelyHook = { _, _, _, name in
            guard name == "item (2)", hooked.claim() else { return nil }
            do {
                try put(targetItem, "occupied-data-modified", replacing: true)
                changedState.set(try treeState(targetItem))
            } catch {
                XCTFail("\(error)")
            }
            return nil
        }
        f.fault = { event, _, _ in
            if event == "beforeVolumeCopy" { _ = copyStarted.claim() }
        }
        let error = await f.error {
            try await f.move([f.url("source/item")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertFalse(copyStarted.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("target/item"))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(targetItem), changedState.value)
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 6 (K4a): Keep Both `[same/local, source/item]` via `targetLink` (only `item` occupied);
    /// exclusive rename hook switches `targetLink` to a folder containing only foreign `local` ->
    /// `itemChangedSinceOperation(targetLink)`, foreign folder and source unchanged, `local` back with same identity.
    func testVolumeMoveKeepBothTargetLinkSwitchedDuringRenameRollsBackSafely() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let otherTarget = f.root.path + "/otherTarget"
        let targetLink = f.root.path + "/targetLink"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/local", "our-local")
        try put(f.source + "/item", "our-item")
        try put(f.target + "/item", "occupied-item")
        try put(otherTarget + "/local", "FOREIGN-LOCAL")
        let localBefore = try treeState(f.same + "/local", .removal)
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let sourceBefore = try treeState(f.source)
        let occupiedBefore = try treeState(f.target + "/item")
        let hooked = OnceFlag()
        let foreignInHook = StateLog()
        f.renameExclusivelyHook = { _, _, _, name in
            guard name == "item (2)", hooked.claim() else { return nil }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
            do { foreignInHook.set(try treeState(otherTarget)) } catch { XCTFail("\(error)") }
            return nil
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/item")], to: URL(exactPath: targetLink),
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: targetLink))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try treeState(otherTarget), foreignInHook.value)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try treeState(f.same + "/local", .removal), localBefore)
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("same/local")), localID)
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore)
    }

    /// Seventh Audit point 6 (K4b): Replace `[same/local, source/item]` via `targetLink` (only `item` occupied);
    /// `swapHook` switches `targetLink` to a folder containing only foreign `local` and returns `EXDEV` ->
    /// `.rollbackFailed`, `{targetLink/item, target/item, source/item}`, uncertain first two, foreign and source unchanged, `local` back.
    func testVolumeMoveReplaceTargetLinkSwitchedOnEXDEVReportsUnclearAndRollsBackSafely() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let otherTarget = f.root.path + "/otherTarget"
        let targetLink = f.root.path + "/targetLink"
        XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossTargets = [targetLink]
        try put(f.same + "/local", "our-local")
        try put(f.source + "/item", "our-item")
        try put(f.target + "/item", "occupied-item")
        try put(otherTarget + "/local", "FOREIGN-LOCAL")
        let localBefore = try treeState(f.same + "/local", .removal)
        let localID = try FileObjectIdentity.capture(at: f.url("same/local"))
        let sourceBefore = try treeState(f.source)
        let occupiedBefore = try treeState(f.target + "/item")
        let hooked = OnceFlag()
        let foreignInHook = StateLog()
        f.swapHook = { _, _ in
            guard hooked.claim() else { return nil }
            XCTAssertEqual(unlink(targetLink), 0)
            XCTAssertEqual(symlink(otherTarget, targetLink), 0)
            do { foreignInHook.set(try treeState(otherTarget)) } catch { XCTFail("\(error)") }
            return EXDEV
        }
        let error = await f.error {
            try await f.move([f.url("same/local"), f.url("source/item")], to: URL(exactPath: targetLink),
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        assertPlaces(
            failure,
            affected: [targetLink + "/item", f.target + "/item", f.source + "/item"],
            uncertain: [targetLink + "/item", f.target + "/item"],
            text(error)
        )
        XCTAssertEqual(try treeState(otherTarget), foreignInHook.value)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try treeState(f.same + "/local", .removal), localBefore)
        XCTAssertEqual(try FileObjectIdentity.capture(at: f.url("same/local")), localID)
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore)
    }

    // MARK: G2b-2 Replace with atomic exchange across volumes

    private func hiddenFolderName(
        in directory: String,
        _ label: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String? {
        let hidden = try listedNames(atPath: directory).filter { $0.hasPrefix(".range-commander-recovery-") }
        XCTAssertEqual(hidden.count, 1, "\(label): expected 1 hidden folder in \(directory), found \(hidden)", file: file, line: line)
        return hidden.first
    }

    /// Seventh Audit point 8 (R1) and eighth Audit point 2:
    /// file, empty file, folder (`makeSmallTree`), and broken symlink replacing a file or folder,
    /// with and without fixed identities. A broken link with fixed identities is refused before any question.
    func testVolumeMoveReplaceKindsOverFileAndFolder() async throws {
        let sourceKinds = ["file", "empty", "folder", "link"]
        let targetKinds = ["file", "folder"]
        for sourceKind in sourceKinds {
            for targetKind in targetKinds {
                for identityBound in [false, true] {
                    let label = "src=\(sourceKind) dst=\(targetKind) identityBound=\(identityBound)"
                    do {
                        let f = try CrossVolumeFixture(in: fixtureRoot())
                        switch sourceKind {
                        case "file":
                            try put(f.source + "/item", "source-data")
                            XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                        case "empty":
                            try put(f.source + "/item", "")
                        case "folder":
                            try makeSmallTree(at: f.source + "/item")
                        default:
                            XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0, label)
                        }
                        if targetKind == "file" {
                            try put(f.target + "/item", "occupied-data")
                            XCTAssertEqual(setxattr(f.target + "/item", "com.example.orig", "orig", 4, 0, 0), 0, label)
                        } else {
                            try makeSmallTree(at: f.target + "/item")
                        }
                        let rootBefore = try treeState(f.root.path)
                        let sourceCopied = try treeState(f.source + "/item", .copied)
                        let occupiedRemoval = try treeState(f.target + "/item", .removal)
                        let expectedSources: [FileObjectIdentity]? = identityBound
                            ? [try FileObjectIdentity.capture(at: f.url("source/item"))] : nil
                        let expectedTarget: FileObjectIdentity? = identityBound
                            ? try FileObjectIdentity.capture(at: f.url("target")) : nil
                        let asks = StepLog()

                        if sourceKind == "link" && identityBound {
                            let error = await f.error {
                                try await f.move([f.url("source/item")],
                                                 expectedSourceIdentities: expectedSources,
                                                 expectedTargetIdentity: expectedTarget,
                                                 resolveConflict: { src, dst in
                                                     asks.add(src.lastPathComponent, dst.lastPathComponent)
                                                     return CopyConflictDecision(choice: .replace)
                                                 })
                            }
                            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), label)
                            XCTAssertEqual(asks.steps.count, 0, label)
                            XCTAssertFalse(f.history.canUndo, label)
                            XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                            XCTAssertEqual(f.removeLog.steps, [], label)
                            XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                        } else {
                            f.useIsolatedTrash = true
                            let removeLog = f.removeLog
                            let trashedCheck = OnceFlag()
                            f.trashHook = { _, _ in
                                if trashedCheck.claim() {
                                    XCTAssertEqual(removeLog.steps, [], "\(label): removeLog must be empty when trashing")
                                }
                            }
                            try await f.move([f.url("source/item")],
                                             expectedSourceIdentities: expectedSources,
                                             expectedTargetIdentity: expectedTarget,
                                             resolveConflict: { src, dst in
                                                 asks.add(src.lastPathComponent, dst.lastPathComponent)
                                                 return CopyConflictDecision(choice: .replace)
                                             })
                            XCTAssertTrue(trashedCheck.isClaimed, label)
                            XCTAssertEqual(asks.steps.count, 1, label)
                            XCTAssertTrue(f.history.canUndo, label)
                            XCTAssertEqual(f.results.map(\.outcome), [.replaced], label)
                            XCTAssertEqual(try listedNames(atPath: f.source), [], label)
                            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                            XCTAssertEqual(try treeState(f.target + "/item", .copied), sourceCopied, label)
                            XCTAssertEqual(try listedNames(atPath: f.trash), ["item"], label)
                            XCTAssertEqual(try treeState(f.trash + "/item", .removal), occupiedRemoval, label)
                        }
                    } catch {
                        XCTFail("\(label): \(text(error))")
                    }
                }
            }
        }
    }

    /// Seventh Audit point 8 (R2) and eighth Audit point 6:
    /// `[same/x, source/item, same/y]`, all regular files, all Replace, with and without fixed identities.
    /// Every injected error or cancellation rolls everything back cleanly; appending in `afterFinishing` keeps the change and rolls back the rest.
    func testVolumeMoveReplaceErrorsAndCancellationsRollBackCleanly() async throws {
        let cases = [
            "beforeVolumeCopy-injected",
            "beforeVolumeCopy-cancel",
            "volumeReplaceStarting-injected",
            "volumeReplaceStarting-cancel",
            "volumeReplacePublished-injected",
            "volumeReplaced-injected",
            "flush-EIO",
            "trash-1",
            "trash-2",
            "trash-3",
            "beforeFinishing-cancel",
            "first-remove-EIO",
            "afterFinishing-append"
        ]
        for caseName in cases {
            for identityBound in [false, true] {
                let label = "\(caseName) identityBound=\(identityBound)"
                do {
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    f.useIsolatedTrash = true
                    try put(f.same + "/x", "same-x")
                    try put(f.source + "/item", "source-item")
                    try put(f.same + "/y", "same-y")
                    try put(f.target + "/x", "orig-x")
                    try put(f.target + "/item", "orig-item")
                    try put(f.target + "/y", "orig-y")
                    let rootBefore = try treeState(f.root.path, .removal)
                    let sameBefore = try treeState(f.same, .removal)
                    let targetBefore = try treeState(f.target, .removal)
                    let sources = [f.url("same/x"), f.url("source/item"), f.url("same/y")]
                    let expectedSources: [FileObjectIdentity]? = identityBound
                        ? try sources.map { try FileObjectIdentity.capture(at: $0) } : nil
                    let expectedTarget: FileObjectIdentity? = identityBound
                        ? try FileObjectIdentity.capture(at: f.url("target")) : nil
                    let hooked = OnceFlag()
                    let changedSourceState = StateLog()
                    let sourceItemPath = f.source + "/item"

                    switch caseName {
                    case "beforeVolumeCopy-injected":
                        f.fault = { event, _, _ in
                            guard event == "beforeVolumeCopy", hooked.claim() else { return }
                            throw Injected()
                        }
                    case "beforeVolumeCopy-cancel":
                        f.fault = { event, _, _ in
                            guard event == "beforeVolumeCopy", hooked.claim() else { return }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    case "volumeReplaceStarting-injected":
                        f.fault = { event, _, _ in
                            guard event == "volumeReplaceStarting", hooked.claim() else { return }
                            throw Injected()
                        }
                    case "volumeReplaceStarting-cancel":
                        f.fault = { event, _, _ in
                            guard event == "volumeReplaceStarting", hooked.claim() else { return }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    case "volumeReplacePublished-injected":
                        f.fault = { event, _, _ in
                            guard event == "volumeReplacePublished", hooked.claim() else { return }
                            throw Injected()
                        }
                    case "volumeReplaced-injected":
                        f.fault = { event, _, _ in
                            guard event == "volumeReplaced", hooked.claim() else { return }
                            throw Injected()
                        }
                    case "flush-EIO":
                        f.flushHook = { _, _ in
                            guard hooked.claim() else { return nil }
                            return EIO
                        }
                    case "trash-1", "trash-2", "trash-3":
                        let targetStep = caseName == "trash-1" ? 1 : (caseName == "trash-2" ? 2 : 3)
                        f.trashHook = { step, _ in
                            guard step == targetStep, hooked.claim() else { return }
                            throw Injected()
                        }
                    case "beforeFinishing-cancel":
                        f.fault = { event, _, _ in
                            guard event == "beforeFinishing", hooked.claim() else { return }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    case "first-remove-EIO":
                        f.removeHook = { step, _, _, _ in
                            guard step == 1, hooked.claim() else { return nil }
                            return EIO
                        }
                    case "afterFinishing-append":
                        f.fault = { event, _, _ in
                            guard event == "afterFinishing", hooked.claim() else { return }
                            try append("!", to: sourceItemPath)
                            changedSourceState.set(try treeState(sourceItemPath))
                        }
                    default:
                        XCTFail("Unknown case: \(caseName)")
                    }

                    let error = await f.error {
                        try await f.move(sources,
                                         expectedSourceIdentities: expectedSources,
                                         expectedTargetIdentity: expectedTarget,
                                         resolveConflict: { _, _ in
                                             CopyConflictDecision(choice: .replace, applyToRemaining: true)
                                         })
                    }
                    XCTAssertTrue(hooked.isClaimed, label)
                    XCTAssertFalse(f.history.canUndo, label)
                    XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                    XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["item", "x", "y"], label)

                    switch caseName {
                    case "beforeVolumeCopy-injected", "volumeReplaceStarting-injected",
                         "volumeReplacePublished-injected", "volumeReplaced-injected",
                         "trash-1", "trash-2", "trash-3":
                        XCTAssertTrue(error is Injected, "\(label): \(text(error))")
                        XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, label)
                    case "beforeVolumeCopy-cancel", "volumeReplaceStarting-cancel", "beforeFinishing-cancel":
                        XCTAssertTrue(error is CancellationError, "\(label): \(text(error))")
                        XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, label)
                    case "flush-EIO":
                        if case FileManagerError.writeFailed(_, EIO)? = error as? FileManagerError {
                            // Expected writeFailed(_, EIO)
                        } else {
                            XCTFail("\(label): expected writeFailed(_, EIO), got \(text(error))")
                        }
                        XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, label)
                    case "first-remove-EIO":
                        XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), EIO)), label)
                        XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, label)
                    case "afterFinishing-append":
                        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), label)
                        XCTAssertEqual(try treeState(sourceItemPath), changedSourceState.value, label)
                        XCTAssertEqual(try listedNames(atPath: f.source), ["item"], label)
                        XCTAssertEqual(try treeState(f.same, .removal), sameBefore, label)
                        XCTAssertEqual(try treeState(f.target, .removal), targetBefore, label)
                    default:
                        XCTFail("Unknown case: \(caseName)")
                    }
                } catch {
                    XCTFail("\(label): \(text(error))")
                }
            }
        }
    }

    /// Seventh Audit point 8 (R3a): `swapHook` before the second swap moves O to `root/aside` and puts a foreign file at `target/item` ->
    /// `itemChangedSinceOperation(target/item)`, foreign `.removal` back, only `item` in `target`.
    func testVolumeMoveReplaceSwapRaceReturnsForeignItem() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let asidePath = f.root.path + "/aside"
        let swapCalls = StepLog()
        let hooked = OnceFlag()
        let foreignInHook = StateLog()
        f.swapHook = { a, b in
            let step = swapCalls.add(a.lastPathComponent, b.lastPathComponent)
            guard step == 2, hooked.claim() else { return nil }
            XCTAssertEqual(rename(targetItem, asidePath), 0)
            do {
                try put(targetItem, "foreign-data")
                foreignInHook.set(try treeState(targetItem, .removal))
            } catch {
                XCTFail("\(error)")
            }
            return nil
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(swapCalls.steps.count, 3)
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("target/item"))))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try treeState(targetItem, .removal), foreignInHook.value)
        XCTAssertEqual(try treeState(asidePath, .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
    }

    /// Seventh Audit point 8 (R3b): same as R3a, but the third swap returns `EIO` ->
    /// `.rollbackFailed`, `{target/item, H1/item, source/item}`, uncertain empty, foreign in `H1/item`, copy in `target/item`.
    func testVolumeMoveReplaceSwapBackFailureReportsAllThreePlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let asidePath = f.root.path + "/aside"
        let swapCalls = StepLog()
        let hooked2 = OnceFlag()
        let hooked3 = OnceFlag()
        let foreignInHook = StateLog()
        f.swapHook = { a, b in
            let step = swapCalls.add(a.lastPathComponent, b.lastPathComponent)
            if step == 2, hooked2.claim() {
                XCTAssertEqual(rename(targetItem, asidePath), 0)
                do {
                    try put(targetItem, "foreign-data")
                    foreignInHook.set(try treeState(targetItem, .removal))
                } catch {
                    XCTFail("\(error)")
                }
                return nil
            }
            if step == 3, hooked3.claim() {
                return EIO
            }
            return nil
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked2.isClaimed)
        XCTAssertTrue(hooked3.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h1 = try hiddenFolderName(in: f.target, "R3b") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.target + "/" + h1 + "/item", f.source + "/item"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item", .removal), foreignInHook.value)
        XCTAssertEqual(try treeState(f.target + "/item", .copied), sourceCopied)
        XCTAssertEqual(try treeState(asidePath, .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
    }

    /// Seventh Audit point 8 (R3c): `volumeReplaced` appends to the copy ->
    /// `.rollbackFailed`, `{target/item, H1/item, source/item}`, uncertain empty, copy and O stay in place.
    func testVolumeMoveReplaceModifiedCopyAfterPublishRefusesRollback() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let hooked = OnceFlag()
        let modifiedCopy = StateLog()
        f.fault = { event, _, _ in
            guard event == "volumeReplaced", hooked.claim() else { return }
            try append("x", to: targetItem)
            modifiedCopy.set(try treeState(targetItem))
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h1 = try hiddenFolderName(in: f.target, "R3c") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.target + "/" + h1 + "/item", f.source + "/item"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try treeState(targetItem), modifiedCopy.value)
        XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
    }

    /// Seventh Audit point 8 (R3d): `volumeReplaced` moves source to `root/gone` and throws `Injected` ->
    /// `.rollbackFailed`, `{target/item, H1/item, source/item}`, uncertain `{source/item}`, copy and O stay in place.
    func testVolumeMoveReplaceMovedSourceAfterPublishRefusesRollback() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceRemoval = try treeState(f.source + "/item", .removal)
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let sourceItem = f.source + "/item"
        let gonePath = f.root.path + "/gone"
        let hooked = OnceFlag()
        f.fault = { event, _, _ in
            guard event == "volumeReplaced", hooked.claim() else { return }
            XCTAssertEqual(rename(sourceItem, gonePath), 0)
            throw Injected()
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h1 = try hiddenFolderName(in: f.target, "R3d") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.target + "/" + h1 + "/item", f.source + "/item"],
            uncertain: [f.source + "/item"],
            text(error)
        )
        XCTAssertEqual(try treeState(f.target + "/item", .copied), sourceCopied)
        XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try treeState(gonePath, .removal), sourceRemoval)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
    }

    /// Seventh Audit point 8 (R3e): folder, `Injected` in `beforeFinishing`, first `remove` creates `H2/copy/foreign` ->
    /// `.rollbackFailed`, `{target/item, trash/item, source/item, H2/copy}`, uncertain `{trash/item}`, O back, `foreign` stays.
    func testVolumeMoveReplaceForeignFileInAsideCopyStopsStrictRemoval() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try makeSmallTree(at: f.source + "/item")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetDir = f.target
        let faultHooked = OnceFlag()
        let removeHooked = OnceFlag()
        let h2Box = LockedBox<String>()
        let foreignInHook = StateLog()
        f.fault = { event, _, _ in
            guard event == "beforeFinishing", faultHooked.claim() else { return }
            throw Injected()
        }
        f.removeHook = { step, _, _, _ in
            guard step == 1, removeHooked.claim() else { return nil }
            do {
                let hidden = try listedNames(atPath: targetDir).filter { $0.hasPrefix(".range-commander-recovery-") }
                XCTAssertEqual(hidden.count, 1, "Expected H2 in target, found \(hidden)")
                if let h2 = hidden.first {
                    h2Box.set(h2)
                    let foreignPath = targetDir + "/" + h2 + "/copy/foreign"
                    try put(foreignPath, "foreign-data")
                    foreignInHook.set(try treeState(foreignPath))
                }
            } catch {
                XCTFail("\(error)")
            }
            return nil
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(faultHooked.isClaimed)
        XCTAssertTrue(removeHooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h2 = h2Box.value else {
            return XCTFail("H2 was not captured in removeHook")
        }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.trash + "/item", f.source + "/item", f.target + "/" + h2 + "/copy"],
            uncertain: [f.trash + "/item"],
            text(error)
        )
        XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try treeState(f.target + "/" + h2 + "/copy/foreign"), foreignInHook.value)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 8 (R3f): `Injected` in `beforeFinishing`, `returnStarting` puts a foreign file at `target/item` ->
    /// `.rollbackFailed`, `{target/item, trash/item, source/item, H2/copy}`, uncertain empty, copy in `H2/copy`, O in Trash.
    func testVolumeMoveReplaceForeignAtDestinationDuringReturnKeepsBoth() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let finishingHooked = OnceFlag()
        let returnHooked = OnceFlag()
        let foreignInHook = StateLog()
        f.fault = { event, _, _ in
            if event == "beforeFinishing", finishingHooked.claim() {
                throw Injected()
            }
            if event == "returnStarting", returnHooked.claim() {
                try put(targetItem, "foreign-data")
                foreignInHook.set(try treeState(targetItem))
            }
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(finishingHooked.isClaimed)
        XCTAssertTrue(returnHooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h2 = try hiddenFolderName(in: f.target, "R3f") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.trash + "/item", f.source + "/item", f.target + "/" + h2 + "/copy"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try treeState(targetItem), foreignInHook.value)
        XCTAssertEqual(try treeState(f.target + "/" + h2 + "/copy", .copied), sourceCopied)
        XCTAssertEqual(try treeState(f.trash + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 8 (R3g): folder with `a` and `b`, then free `source/remote`; `beforeVolumeCopy` for `remote`
    /// appends to `target/item/b` -> `.rollbackFailed`, `{target/item, H1/item, source/item}`, uncertain empty, Trash not called, O stays in H1.
    func testVolumeMoveReplaceModifiedCopyBeforeTrashRefusesTrashing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        // useIsolatedTrash stays false so any Trash call immediately fails the test.
        XCTAssertEqual(mkdir(f.source + "/item", 0o755), 0)
        try put(f.source + "/item/a", "data-a")
        try put(f.source + "/item/b", "data-b")
        try put(f.source + "/remote", "remote-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let hooked = OnceFlag()
        let modifiedCopy = StateLog()
        f.fault = { event, src, _ in
            guard event == "beforeVolumeCopy", src.lastPathComponent == "remote", hooked.claim() else { return }
            try append("x", to: targetItem + "/b")
            modifiedCopy.set(try treeState(targetItem))
        }
        let error = await f.error {
            try await f.move([f.url("source/item"), f.url("source/remote")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h1 = try hiddenFolderName(in: f.target, "R3g") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.target + "/" + h1 + "/item", f.source + "/item"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), [h1, "item"].sorted())
        XCTAssertEqual(try treeState(targetItem), modifiedCopy.value)
        XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 8 (R3h): `Injected` in `beforeFinishing`, `returnPlaced` moves source to `root/gone` ->
    /// `.rollbackFailed`, `{target/item, trash/item, source/item, H2/copy}`, uncertain `{trash/item, source/item}`, O back, complete copy in `H2/copy`.
    func testVolumeMoveReplaceMovedSourceDuringReturnKeepsAsideCopy() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceRemoval = try treeState(f.source + "/item", .removal)
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let sourceItem = f.source + "/item"
        let gonePath = f.root.path + "/gone"
        let finishingHooked = OnceFlag()
        let placedHooked = OnceFlag()
        f.fault = { event, _, _ in
            if event == "beforeFinishing", finishingHooked.claim() {
                throw Injected()
            }
            if event == "returnPlaced", placedHooked.claim() {
                XCTAssertEqual(rename(sourceItem, gonePath), 0)
            }
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(finishingHooked.isClaimed)
        XCTAssertTrue(placedHooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        guard let h2 = try hiddenFolderName(in: f.target, "R3h") else { return }
        assertPlaces(
            failure,
            affected: [f.target + "/item", f.trash + "/item", f.source + "/item", f.target + "/" + h2 + "/copy"],
            uncertain: [f.trash + "/item", f.source + "/item"],
            text(error)
        )
        XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(f.target + "/" + h2 + "/copy", .copied), sourceCopied)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try treeState(gonePath, .removal), sourceRemoval)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
    }

    /// Seventh Audit point 8 (R3i) and eighth Audit point 6:
    /// Variant 1 (no fixed identities, via `targetLink` in `extraCrossTargets`): switching `targetLink` in `beforeVolumeCopy` for `remote` ->
    /// `itemChangedSinceOperation(targetLink)`, all back, H disappears.
    /// Variant 2 (direct `target`, with and without fixed identities): replacing `target` with a new folder containing foreign `item` ->
    /// `.rollbackFailed`, `{target/item, movedTarget/item, target/H1/item, movedTarget/H1/item, source/item}`, uncertain first four.
    func testVolumeMoveReplaceTargetLinkSwitchAndTargetFolderReplacement() async throws {
        // Variant 1: symlink switch via targetLink (no fixed identities)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let otherTarget = f.root.path + "/otherTarget"
            let targetLink = f.root.path + "/targetLink"
            XCTAssertEqual(mkdir(otherTarget, 0o755), 0)
            XCTAssertEqual(symlink(f.target, targetLink), 0)
            f.extraCrossTargets = [targetLink]
            try put(f.source + "/item", "source-item")
            try put(f.source + "/remote", "source-remote")
            try put(f.target + "/item", "orig-item")
            try put(otherTarget + "/item", "FOREIGN-ITEM")
            let sourceBefore = try treeState(f.source)
            let occupiedRemoval = try treeState(f.target + "/item", .removal)
            let hooked = OnceFlag()
            let foreignInHook = StateLog()
            f.fault = { event, src, _ in
                guard event == "beforeVolumeCopy", src.lastPathComponent == "remote", hooked.claim() else { return }
                XCTAssertEqual(unlink(targetLink), 0)
                XCTAssertEqual(symlink(otherTarget, targetLink), 0)
                foreignInHook.set(try treeState(otherTarget))
            }
            let error = await f.error {
                try await f.move([f.url("source/item"), f.url("source/remote")], to: URL(exactPath: targetLink),
                                 resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            }
            XCTAssertTrue(hooked.isClaimed, "R3i variant 1")
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: targetLink))), "R3i variant 1")
            XCTAssertFalse(f.history.canUndo, "R3i variant 1")
            XCTAssertEqual(try treeState(otherTarget), foreignInHook.value, "R3i variant 1")
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], "R3i variant 1: H must disappear")
            XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval, "R3i variant 1")
            XCTAssertEqual(try treeState(f.source), sourceBefore, "R3i variant 1")
            XCTAssertEqual(try listedNames(atPath: f.trash), [], "R3i variant 1")
        } catch {
            XCTFail("R3i variant 1: \(text(error))")
        }

        // Variant 2: replacing target folder directly, both with and without fixed identities
        for identityBound in [false, true] {
            let label = "R3i variant 2 identityBound=\(identityBound)"
            do {
                let f = try CrossVolumeFixture(in: fixtureRoot())
                let movedTarget = f.root.path + "/movedTarget"
                let realTarget = f.target
                try put(f.source + "/item", "source-item")
                try put(f.source + "/remote", "source-remote")
                try put(realTarget + "/item", "orig-item")
                let sourceBefore = try treeState(f.source)
                let sourceCopied = try treeState(f.source + "/item", .copied)
                let occupiedRemoval = try treeState(realTarget + "/item", .removal)
                let sources = [f.url("source/item"), f.url("source/remote")]
                let expectedSources: [FileObjectIdentity]? = identityBound
                    ? try sources.map { try FileObjectIdentity.capture(at: $0) } : nil
                let expectedTarget: FileObjectIdentity? = identityBound
                    ? try FileObjectIdentity.capture(at: f.url("target")) : nil
                let hooked = OnceFlag()
                let foreignInHook = StateLog()
                f.fault = { event, src, _ in
                    guard event == "beforeVolumeCopy", src.lastPathComponent == "remote", hooked.claim() else { return }
                    XCTAssertEqual(rename(realTarget, movedTarget), 0)
                    XCTAssertEqual(mkdir(realTarget, 0o755), 0)
                    try put(realTarget + "/item", "FOREIGN-ITEM")
                    foreignInHook.set(try treeState(realTarget + "/item"))
                }
                let error = await f.error {
                    try await f.move(sources,
                                     expectedSourceIdentities: expectedSources,
                                     expectedTargetIdentity: expectedTarget,
                                     resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
                }
                XCTAssertTrue(hooked.isClaimed, label)
                let failure = error as? LocalCopyExecutionFailure
                XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(label): \(text(error))")
                XCTAssertFalse(f.history.canUndo, label)
                if let h1 = try hiddenFolderName(in: movedTarget, label) {
                    let uncertain = [
                        realTarget + "/item",
                        movedTarget + "/item",
                        realTarget + "/" + h1 + "/item",
                        movedTarget + "/" + h1 + "/item"
                    ]
                    assertPlaces(failure, affected: uncertain + [f.source + "/item"], uncertain: uncertain, "\(label): \(text(error))")
                    XCTAssertEqual(try treeState(realTarget + "/item"), foreignInHook.value, label)
                    XCTAssertEqual(try treeState(movedTarget + "/item", .copied), sourceCopied, label)
                    XCTAssertEqual(try treeState(movedTarget + "/" + h1 + "/item", .removal), occupiedRemoval, label)
                    XCTAssertEqual(try treeState(f.source), sourceBefore, label)
                    XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                }
            } catch {
                XCTFail("\(label): \(text(error))")
            }
        }
    }

    /// Seventh Audit point 8 (R3j) and eighth Audit point 6:
    /// Case 1: broken link, `beforeVolumeCopy` sets H1 mode to 0555 -> `writeFailed(target/item, EACCES)`, all back.
    /// Case 2: file, `beforeVolumeCopy` creates non-empty foreign folder `H1/item` -> `.partialUncertain`, `{target/H1}`, uncertain empty.
    func testVolumeMoveReplaceStagingPermissionAndForeignFolder() async throws {
        // Case 1: broken link with read-only H1 (0555)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0)
            try put(f.target + "/item", "orig-data")
            let rootBefore = try treeState(f.root.path, .removal)
            let targetDir = f.target
            let hooked = OnceFlag()
            f.fault = { event, _, _ in
                guard event == "beforeVolumeCopy", hooked.claim() else { return }
                let hidden = try listedNames(atPath: targetDir).filter { $0.hasPrefix(".range-commander-recovery-") }
                XCTAssertEqual(hidden.count, 1, "R3j case 1: expected H1, found \(hidden)")
                if let h1 = hidden.first {
                    XCTAssertEqual(chmod(targetDir + "/" + h1, 0o555), 0)
                }
            }
            let error = await f.error {
                try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            }
            XCTAssertTrue(hooked.isClaimed, "R3j case 1")
            XCTAssertEqual(text(error), text(FileManagerError.writeFailed(f.url("target/item"), EACCES)), "R3j case 1")
            XCTAssertFalse(f.history.canUndo, "R3j case 1")
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], "R3j case 1")
            XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, "R3j case 1")
        } catch {
            XCTFail("R3j case 1: \(text(error))")
        }

        // Case 2: file with non-empty foreign folder `H1/item`
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/item", "source-data")
            try put(f.target + "/item", "orig-data")
            let sourceBefore = try treeState(f.source)
            let occupiedBefore = try treeState(f.target + "/item")
            let targetDir = f.target
            let hooked = OnceFlag()
            let h1Box = LockedBox<String>()
            let foreignInHook = StateLog()
            f.fault = { event, _, _ in
                guard event == "beforeVolumeCopy", hooked.claim() else { return }
                let hidden = try listedNames(atPath: targetDir).filter { $0.hasPrefix(".range-commander-recovery-") }
                XCTAssertEqual(hidden.count, 1, "R3j case 2: expected H1, found \(hidden)")
                if let h1 = hidden.first {
                    h1Box.set(h1)
                    let blocker = targetDir + "/" + h1 + "/item"
                    XCTAssertEqual(mkdir(blocker, 0o755), 0)
                    try put(blocker + "/foreign", "foreign-data")
                    foreignInHook.set(try treeState(blocker))
                }
            }
            let error = await f.error {
                try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            }
            XCTAssertTrue(hooked.isClaimed, "R3j case 2")
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .partialUncertain, "R3j case 2: \(text(error))")
            XCTAssertFalse(f.history.canUndo, "R3j case 2")
            guard let h1 = h1Box.value else {
                return XCTFail("R3j case 2: H1 was not captured")
            }
            assertPlaces(failure, affected: [f.target + "/" + h1], uncertain: [], "R3j case 2: \(text(error))")
            XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item"), foreignInHook.value, "R3j case 2")
            XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore, "R3j case 2")
            XCTAssertEqual(try treeState(f.source), sourceBefore, "R3j case 2")
            XCTAssertEqual(try listedNames(atPath: f.trash), [], "R3j case 2")
        } catch {
            XCTFail("R3j case 2: \(text(error))")
        }
    }

    /// Seventh Audit point 8 (R4): `[source/a, source/b]`, both Replace, second `remove` returns `EIO` ->
    /// `.partialUncertain`, `{target/a, target/b, trash/a, trash/b}`, uncertain empty, `a` removed, `b` unchanged, originals in Trash `.removal`.
    func testVolumeMoveReplacePartialRemovalReportsCopiesAndTrashedOriginals() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.source + "/a", "source-a")
        try put(f.source + "/b", "source-b")
        try put(f.target + "/a", "orig-a")
        try put(f.target + "/b", "orig-b")
        let aCopied = try treeState(f.source + "/a", .copied)
        let bCopied = try treeState(f.source + "/b", .copied)
        let bBefore = try treeState(f.source + "/b")
        let origARemoval = try treeState(f.target + "/a", .removal)
        let origBRemoval = try treeState(f.target + "/b", .removal)
        let failed = OnceFlag()
        f.removeHook = { step, _, _, _ in
            guard step == 2, failed.claim() else { return nil }
            return EIO
        }
        let error = await f.error {
            try await f.move([f.url("source/a"), f.url("source/b")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace, applyToRemaining: true) })
        }
        XCTAssertTrue(failed.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .partialUncertain, text(error))
        XCTAssertFalse(f.history.canUndo)
        assertPlaces(
            failure,
            affected: [f.target + "/a", f.target + "/b", f.trash + "/a", f.trash + "/b"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try listedNames(atPath: f.source), ["b"])
        XCTAssertEqual(try treeState(f.source + "/b"), bBefore)
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b"])
        XCTAssertEqual(try treeState(f.target + "/a", .copied), aCopied)
        XCTAssertEqual(try treeState(f.target + "/b", .copied), bCopied)
        XCTAssertEqual(try listedNames(atPath: f.trash).sorted(), ["a", "b"])
        XCTAssertEqual(try treeState(f.trash + "/a", .removal), origARemoval)
        XCTAssertEqual(try treeState(f.trash + "/b", .removal), origBRemoval)
    }

    /// Seventh Audit point 8 (R5): `[source/item, same/item]` and `[same/item, source/item]`, target initially free, Replace ->
    /// `unsafeDestination(target/item)`, all back.
    func testVolumeMoveReplaceSelfOverlappingBatchIsRefused() async throws {
        let orders: [(label: String, items: [String])] = [
            ("source-then-same", ["source/item", "same/item"]),
            ("same-then-source", ["same/item", "source/item"])
        ]
        for order in orders {
            do {
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.source + "/item", "source-data")
                try put(f.same + "/item", "same-data")
                let rootBefore = try treeState(f.root.path, .removal)
                let error = await f.error {
                    try await f.move(order.items.map { f.url($0) },
                                     resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
                }
                XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("target/item"))), order.label)
                XCTAssertFalse(f.history.canUndo, order.label)
                XCTAssertEqual(try listedNames(atPath: f.target), [], order.label)
                XCTAssertEqual(try treeState(f.root.path, .removal), rootBefore, order.label)
            } catch {
                XCTFail("\(order.label): \(text(error))")
            }
        }
    }

    // MARK: G2b-3 Replace without atomic exchange (HFS+ and FAT modes)

    /// Seventh Audit point 10 (W1) and eighth Audit point 2:
    /// file (with quarantine and custom xattr), empty file, folder (`makeSmallTree`), and broken symlink
    /// replacing a file or folder, in HFS+ and FAT modes, with and without fixed identities.
    /// Broken link with fixed identities is refused before any question in both modes and over both target kinds;
    /// broken link without fixed identities on FAT returns `moveFailed(source/item, ENOTSUP)` with everything back.
    func testVolumeMoveReplaceWithoutExchangeKindsOverFileAndFolder() async throws {
        let modes: [CrossVolumeFixture.ExchangeMode] = [.hfs, .fat]
        let sourceKinds = ["file", "empty", "folder", "link"]
        let targetKinds = ["file", "folder"]
        for mode in modes {
            for sourceKind in sourceKinds {
                for targetKind in targetKinds {
                    for identityBound in [false, true] {
                        let label = "mode=\(mode.rawValue) src=\(sourceKind) dst=\(targetKind) identityBound=\(identityBound)"
                        do {
                            let f = try CrossVolumeFixture(in: fixtureRoot())
                            f.exchangeMode = mode
                            switch sourceKind {
                            case "file":
                                try put(f.source + "/item", "source-data")
                                XCTAssertEqual(setxattr(f.source + "/item", "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0, label)
                                XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                            case "empty":
                                try put(f.source + "/item", "")
                            case "folder":
                                try makeSmallTree(at: f.source + "/item")
                            default:
                                XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0, label)
                            }
                            if targetKind == "file" {
                                try put(f.target + "/item", "occupied-data")
                                XCTAssertEqual(setxattr(f.target + "/item", "com.example.orig", "orig", 4, 0, 0), 0, label)
                            } else {
                                try makeSmallTree(at: f.target + "/item")
                            }
                            let rootBefore = try treeState(f.root.path)
                            let rootRemoval = try treeState(f.root.path, .removal)
                            let sourceBefore = try treeState(f.source)
                            let sourceCopied = try treeState(f.source + "/item", .copied)
                            let occupiedRemoval = try treeState(f.target + "/item", .removal)
                            let expectedSources: [FileObjectIdentity]? = identityBound
                                ? [try FileObjectIdentity.capture(at: f.url("source/item"))] : nil
                            let expectedTarget: FileObjectIdentity? = identityBound
                                ? try FileObjectIdentity.capture(at: f.url("target")) : nil
                            let asks = StepLog()

                            if sourceKind == "link" && identityBound {
                                let error = await f.error {
                                    try await f.move([f.url("source/item")],
                                                     expectedSourceIdentities: expectedSources,
                                                     expectedTargetIdentity: expectedTarget,
                                                     resolveConflict: { src, dst in
                                                         asks.add(src.lastPathComponent, dst.lastPathComponent)
                                                         return CopyConflictDecision(choice: .replace)
                                                     })
                                }
                                XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), label)
                                XCTAssertEqual(asks.steps.count, 0, label)
                                XCTAssertFalse(f.history.canUndo, label)
                                XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                                XCTAssertEqual(f.removeLog.steps, [], label)
                                XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                            } else if sourceKind == "link" && mode == .fat {
                                let error = await f.error {
                                    try await f.move([f.url("source/item")],
                                                     expectedSourceIdentities: expectedSources,
                                                     expectedTargetIdentity: expectedTarget,
                                                     resolveConflict: { src, dst in
                                                         asks.add(src.lastPathComponent, dst.lastPathComponent)
                                                         return CopyConflictDecision(choice: .replace)
                                                     })
                                }
                                XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), ENOTSUP)), label)
                                XCTAssertEqual(asks.steps.count, 1, label)
                                XCTAssertFalse(f.history.canUndo, label)
                                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                                XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                                XCTAssertEqual(try treeState(f.root.path, .removal), rootRemoval, label)
                            } else {
                                f.useIsolatedTrash = true
                                let removeLog = f.removeLog
                                let sourceDir = f.source
                                let hasSecondCopy = mode == .fat && (sourceKind == "file" || sourceKind == "empty")
                                let trashedCheck = OnceFlag()
                                f.trashHook = { _, _ in
                                    if trashedCheck.claim() {
                                        XCTAssertEqual(try treeState(sourceDir), sourceBefore, "\(label): source must be untouched when trashing")
                                        XCTAssertEqual(removeLog.steps, hasSecondCopy ? ["item 0"] : [],
                                                       "\(label): only the first copy may be removed before trashing")
                                    }
                                }
                                try await f.move([f.url("source/item")],
                                                 expectedSourceIdentities: expectedSources,
                                                 expectedTargetIdentity: expectedTarget,
                                                 resolveConflict: { src, dst in
                                                     asks.add(src.lastPathComponent, dst.lastPathComponent)
                                                     return CopyConflictDecision(choice: .replace)
                                                 })
                                XCTAssertTrue(trashedCheck.isClaimed, label)
                                XCTAssertEqual(asks.steps.count, 1, label)
                                XCTAssertTrue(f.history.canUndo, label)
                                XCTAssertEqual(f.results.map(\.outcome), [.replaced], label)
                                XCTAssertEqual(try listedNames(atPath: f.source), [], label)
                                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                                XCTAssertEqual(try treeState(f.target + "/item", .copied), sourceCopied, label)
                                if sourceKind == "file" {
                                    XCTAssertEqual(attributes(f.target + "/item")["com.apple.quarantine"], Data(quarantine.utf8), label)
                                    XCTAssertEqual(attributes(f.target + "/item")["com.example.rc"], Data("val".utf8), label)
                                }
                                XCTAssertEqual(try listedNames(atPath: f.trash), ["item"], label)
                                XCTAssertEqual(try treeState(f.trash + "/item", .removal), occupiedRemoval, label)
                            }
                        } catch {
                            XCTFail("\(label): \(text(error))")
                        }
                    }
                }
            }
        }
    }

    /// Seventh Audit point 10 (W2): file and folder replacing a file in HFS+ and FAT modes.
    /// Every injected error or cancellation rolls everything back cleanly; on FAT the returned file original
    /// has a new inode, so it is verified with `.copied` while source is `.exact` unchanged and target has only `item`.
    func testVolumeMoveReplaceWithoutExchangeErrorsAndCancellationsRollBackCleanly() async throws {
        let modes: [CrossVolumeFixture.ExchangeMode] = [.hfs, .fat]
        let sourceKinds = ["file", "folder"]
        for mode in modes {
            for sourceKind in sourceKinds {
                var cases = [
                    "publishStarting-injected",
                    "publishStarting-cancel",
                    "volumeReplaced-injected",
                    "beforeFinishing-cancel"
                ]
                if mode == .hfs {
                    cases.append("originalSetAside-injected")
                }
                if mode == .fat && sourceKind == "file" {
                    cases.append("publishCopying-injected")
                    cases.append("publishPlaced-injected")
                }
                for caseName in cases {
                    let label = "mode=\(mode.rawValue) src=\(sourceKind) \(caseName)"
                    do {
                        let f = try CrossVolumeFixture(in: fixtureRoot())
                        f.exchangeMode = mode
                        f.useIsolatedTrash = caseName == "beforeFinishing-cancel"
                        if sourceKind == "file" {
                            try put(f.source + "/item", "source-data")
                            XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                        } else {
                            try makeSmallTree(at: f.source + "/item")
                        }
                        try put(f.target + "/item", "orig-data")
                        XCTAssertEqual(setxattr(f.target + "/item", "com.example.orig", "orig", 4, 0, 0), 0, label)
                        let rootRemoval = try treeState(f.root.path, .removal)
                        let sourceBefore = try treeState(f.source)
                        let occupiedCopied = try treeState(f.target + "/item", .copied)
                        let hooked = OnceFlag()

                        switch caseName {
                        case "publishStarting-injected":
                            f.fault = { event, _, _ in
                                guard event == "publishStarting", hooked.claim() else { return }
                                throw Injected()
                            }
                        case "publishStarting-cancel":
                            f.fault = { event, _, _ in
                                guard event == "publishStarting", hooked.claim() else { return }
                                withUnsafeCurrentTask { $0?.cancel() }
                            }
                        case "volumeReplaced-injected":
                            f.fault = { event, _, _ in
                                guard event == "volumeReplaced", hooked.claim() else { return }
                                throw Injected()
                            }
                        case "beforeFinishing-cancel":
                            f.fault = { event, _, _ in
                                guard event == "beforeFinishing", hooked.claim() else { return }
                                withUnsafeCurrentTask { $0?.cancel() }
                            }
                        case "originalSetAside-injected":
                            f.fault = { event, _, _ in
                                guard event == "originalSetAside", hooked.claim() else { return }
                                throw Injected()
                            }
                        case "publishCopying-injected":
                            f.fault = { event, _, _ in
                                guard event == "publishCopying", hooked.claim() else { return }
                                throw Injected()
                            }
                        case "publishPlaced-injected":
                            f.fault = { event, _, _ in
                                guard event == "publishPlaced", hooked.claim() else { return }
                                throw Injected()
                            }
                        default:
                            XCTFail("Unknown case: \(caseName)")
                        }

                        let error = await f.error {
                            try await f.move([f.url("source/item")],
                                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
                        }
                        XCTAssertTrue(hooked.isClaimed, label)
                        XCTAssertFalse(f.history.canUndo, label)
                        if caseName.hasSuffix("-cancel") {
                            XCTAssertTrue(error is CancellationError, "\(label): \(text(error))")
                        } else {
                            XCTAssertTrue(error is Injected, "\(label): \(text(error))")
                        }
                        XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                        XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                        if mode == .hfs {
                            XCTAssertEqual(try treeState(f.root.path, .removal), rootRemoval, label)
                        } else {
                            XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied, label)
                            XCTAssertEqual(try treeState(f.source), sourceBefore, label)
                        }
                    } catch {
                        XCTFail("\(label): \(text(error))")
                    }
                }
            }
        }
    }

    /// Seventh Audit point 10 (W3a): FAT, file; `volumeReplacePublished` moves the second copy to `root/ours`
    /// and puts a foreign file with the same size, mode and mtime at `target/item` ->
    /// `.rollbackFailed`, `{target/item, H2/item, H1/item, source/item}`, uncertain empty, `removeLog` empty.
    func testVolumeMoveReplaceWithoutExchangeSwappedSecondCopyReportsAllFourPlaces() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.exchangeMode = .fat
        f.useIsolatedTrash = true
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let targetItem = f.target + "/item"
        let oursPath = f.root.path + "/ours"
        let hooked = OnceFlag()
        let foreignInHook = StateLog()
        let oursInHook = StateLog()
        f.fault = { event, _, _ in
            guard event == "volumeReplacePublished", hooked.claim() else { return }
            let secondInfo = try status(targetItem)
            XCTAssertEqual(rename(targetItem, oursPath), 0)
            let fd = open(targetItem, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, secondInfo.st_mode & 0o7777)
            XCTAssertGreaterThanOrEqual(fd, 0)
            if fd >= 0 {
                let foreignText = "FOREIGNDATA"
                XCTAssertEqual(foreignText.utf8.count, Int(secondInfo.st_size))
                XCTAssertEqual(write(fd, foreignText, foreignText.utf8.count), foreignText.utf8.count)
                XCTAssertEqual(fchmod(fd, secondInfo.st_mode & 0o7777), 0)
                XCTAssertEqual(futimens(fd, [secondInfo.st_atimespec, secondInfo.st_mtimespec]), 0)
                close(fd)
            }
            let foreignInfo = try status(targetItem)
            XCTAssertEqual(foreignInfo.st_size, secondInfo.st_size)
            XCTAssertEqual(foreignInfo.st_mode, secondInfo.st_mode)
            XCTAssertEqual(foreignInfo.st_mtimespec.tv_sec, secondInfo.st_mtimespec.tv_sec)
            XCTAssertEqual(foreignInfo.st_mtimespec.tv_nsec, secondInfo.st_mtimespec.tv_nsec)
            foreignInHook.set(try treeState(targetItem))
            oursInHook.set(try treeState(oursPath))
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(f.removeLog.steps, [])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        let hidden = try listedNames(atPath: f.target).filter { $0.hasPrefix(".range-commander-recovery-") }.sorted()
        XCTAssertEqual(hidden.count, 2, "W3a: expected H1 and H2, found \(hidden)")
        if hidden.count == 2 {
            assertPlaces(
                failure,
                affected: [
                    f.target + "/item",
                    f.target + "/" + hidden[0] + "/item",
                    f.target + "/" + hidden[1] + "/item",
                    f.source + "/item"
                ],
                uncertain: [],
                text(error)
            )
            let hiddenStates = try hidden.map { try treeState(f.target + "/" + $0 + "/item", .copied) }
            let hiddenRemovals = try hidden.map { try treeState(f.target + "/" + $0 + "/item", .removal) }
            XCTAssertTrue(hiddenStates.contains(sourceCopied), "W3a: expected first copy in H1")
            XCTAssertTrue(hiddenRemovals.contains(occupiedRemoval), "W3a: expected original in H2")
        }
        XCTAssertEqual(try treeState(targetItem), foreignInHook.value)
        XCTAssertEqual(try treeState(oursPath), oursInHook.value)
        XCTAssertEqual(try listedNames(atPath: f.source), ["item"])
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 10 (W3b) and eighth Audit point 6: FAT, file; `publishStarting` overwrites
    /// the first copy with equal-length data keeping mtime (`overwriteKeepingTime`, initial data does not start with `F`) ->
    /// `.rollbackFailed`, `{H1/item, source/item}`, uncertain empty, O back (`.copied`), modified copy stays in H1.
    func testVolumeMoveReplaceWithoutExchangeModifiedFirstCopyRefusesRemoval() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.exchangeMode = .fat
        f.useIsolatedTrash = true
        try put(f.source + "/item", "source-data")
        try put(f.target + "/item", "orig-data")
        let sourceBefore = try treeState(f.source)
        let occupiedCopied = try treeState(f.target + "/item", .copied)
        let hooked = OnceFlag()
        let h1Box = LockedBox<String>()
        let modifiedFirstCopy = StateLog()
        f.fault = { event, item, _ in
            guard event == "publishStarting", hooked.claim() else { return }
            let h1 = item.deletingLastPathComponent().lastPathComponent
            XCTAssertTrue(h1.hasPrefix(".range-commander-recovery-"), "W3b: expected H1, got \(h1)")
            h1Box.set(h1)
            let beforeText = try String(contentsOfFile: item.path, encoding: .utf8)
            XCTAssertEqual(beforeText, "source-data")
            try overwriteKeepingTime(item.path)
            let afterText = try String(contentsOfFile: item.path, encoding: .utf8)
            XCTAssertEqual(afterText, "Fource-data")
            XCTAssertNotEqual(afterText, beforeText)
            modifiedFirstCopy.set(try treeState(item.path))
        }
        let error = await f.error {
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        guard let h1 = h1Box.value else {
            return XCTFail("W3b: H1 was not captured")
        }
        assertPlaces(
            failure,
            affected: [f.target + "/" + h1 + "/item", f.source + "/item"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), [h1, "item"].sorted())
        XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied)
        XCTAssertEqual(try treeState(f.target + "/" + h1 + "/item"), modifiedFirstCopy.value)
        XCTAssertEqual(try listedNames(atPath: f.source), ["item"])
        XCTAssertEqual(try treeState(f.source), sourceBefore)
    }

    /// Seventh Audit point 10 (W3c) and eighth Audit point 6: both modes, file; `publishStarting` creates `H1/foreign` ->
    /// `.partialUncertain`, `{target/H1}`, uncertain empty, O back, source and foreign unchanged.
    func testVolumeMoveReplaceWithoutExchangeForeignInStagingFolderReportsLeftBehind() async throws {
        for mode in [CrossVolumeFixture.ExchangeMode.hfs, .fat] {
            let label = "mode=\(mode.rawValue)"
            do {
                let f = try CrossVolumeFixture(in: fixtureRoot())
                f.exchangeMode = mode
                try put(f.source + "/item", "source-data")
                try put(f.target + "/item", "orig-data")
                let sourceBefore = try treeState(f.source)
                let occupiedRemoval = try treeState(f.target + "/item", .removal)
                let occupiedCopied = try treeState(f.target + "/item", .copied)
                let hooked = OnceFlag()
                let h1Box = LockedBox<String>()
                let foreignInHook = StateLog()
                f.fault = { event, item, _ in
                    guard event == "publishStarting", hooked.claim() else { return }
                    let h1Dir = item.deletingLastPathComponent()
                    let h1 = h1Dir.lastPathComponent
                    XCTAssertTrue(h1.hasPrefix(".range-commander-recovery-"), "\(label): expected H1, got \(h1)")
                    h1Box.set(h1)
                    let foreignPath = h1Dir.path + "/foreign"
                    try put(foreignPath, "foreign-data")
                    foreignInHook.set(try treeState(foreignPath))
                }
                let error = await f.error {
                    try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
                }
                XCTAssertTrue(hooked.isClaimed, label)
                let failure = error as? LocalCopyExecutionFailure
                XCTAssertEqual(failure?.disposition, .partialUncertain, "\(label): \(text(error))")
                XCTAssertFalse(f.history.canUndo, label)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                if let h1 = h1Box.value {
                    assertPlaces(failure, affected: [f.target + "/" + h1], uncertain: [], "\(label): \(text(error))")
                    XCTAssertEqual(try listedNames(atPath: f.target).sorted(), [h1, "item"].sorted(), label)
                    XCTAssertEqual(try listedNames(atPath: f.target + "/" + h1), ["foreign"], label)
                    XCTAssertEqual(try treeState(f.target + "/" + h1 + "/foreign"), foreignInHook.value, label)
                } else {
                    XCTFail("\(label): H1 was not captured")
                }
                if mode == .hfs {
                    XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval, label)
                } else {
                    XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied, label)
                }
                XCTAssertEqual(try treeState(f.source), sourceBefore, label)
            } catch {
                XCTFail("\(label): \(text(error))")
            }
        }
    }

    /// Seventh Audit point 10 (W3d) and eighth Audit point 6: both modes, file; `publishStarting` puts a foreign file
    /// at `target/item` -> `.rollbackFailed`, `{target/item, source/item, H2/item}`, uncertain empty, H1 is gone.
    func testVolumeMoveReplaceWithoutExchangeForeignAtDestinationReportsAllPlaces() async throws {
        for mode in [CrossVolumeFixture.ExchangeMode.hfs, .fat] {
            let label = "mode=\(mode.rawValue)"
            do {
                let f = try CrossVolumeFixture(in: fixtureRoot())
                f.exchangeMode = mode
                try put(f.source + "/item", "source-data")
                try put(f.target + "/item", "orig-data")
                let sourceBefore = try treeState(f.source)
                let occupiedRemoval = try treeState(f.target + "/item", .removal)
                let targetItem = f.target + "/item"
                let hooked = OnceFlag()
                let h1Box = LockedBox<String>()
                let foreignInHook = StateLog()
                f.fault = { event, item, _ in
                    guard event == "publishStarting", hooked.claim() else { return }
                    let h1 = item.deletingLastPathComponent().lastPathComponent
                    XCTAssertTrue(h1.hasPrefix(".range-commander-recovery-"), "\(label): expected H1, got \(h1)")
                    h1Box.set(h1)
                    try put(targetItem, "foreign-data")
                    foreignInHook.set(try treeState(targetItem))
                }
                let error = await f.error {
                    try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
                }
                XCTAssertTrue(hooked.isClaimed, label)
                let failure = error as? LocalCopyExecutionFailure
                XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(label): \(text(error))")
                XCTAssertFalse(f.history.canUndo, label)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                let hidden = try listedNames(atPath: f.target).filter { $0.hasPrefix(".range-commander-recovery-") }
                XCTAssertEqual(hidden.count, 1, "\(label): expected only H2, found \(hidden)")
                if let h1 = h1Box.value {
                    XCTAssertFalse(hidden.contains(h1), "\(label): H1 must be gone")
                } else {
                    XCTFail("\(label): H1 was not captured")
                }
                if let h2 = hidden.first {
                    assertPlaces(
                        failure,
                        affected: [f.target + "/item", f.source + "/item", f.target + "/" + h2 + "/item"],
                        uncertain: [],
                        "\(label): \(text(error))"
                    )
                    XCTAssertEqual(try treeState(f.target + "/" + h2 + "/item", .removal), occupiedRemoval, label)
                }
                XCTAssertEqual(try treeState(targetItem), foreignInHook.value, label)
                XCTAssertEqual(try treeState(f.source), sourceBefore, label)
            } catch {
                XCTFail("\(label): \(text(error))")
            }
        }
    }

    // MARK: G2c-1 Undo of cross-volume moves (free name and Keep Both)

    /// Twelfth Audit point 7 (U0) and point 8 (UN1): Undo of a single cross-volume file move to a free name.
    func testVolumeUndoFreeFile() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.source + "/item", "hello-u0")
        let sourceCopied = try treeState(f.source + "/item", .copied)

        try await f.move([f.url("source/item")])
        XCTAssertTrue(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])

        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count
        let (error, progress, reports) = try await f.runUndo()
        XCTAssertNil(error, text(error))
        XCTAssertEqual(progress.completed.map(plain), [plain(f.url("target/item"))])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(reports.map { "\($0.0)/\($0.1)" }, ["1/2", "2/2"])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertGreaterThan(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(Array(f.removeLog.steps.dropFirst(removeStart)), ["item 0"])
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try listedNames(atPath: f.source), ["item"])
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
    }

    /// Twelfth Audit point 7 (U1): 16 combinations of free/keepBoth x file/empty/folder/link x identityBound.
    func testVolumeUndoFreeAndKeepBothKinds() async throws {
        let choices = ["free", "keepBoth"]
        let kinds = ["file", "empty", "folder", "link"]
        for choice in choices {
            for kind in kinds {
                for identityBound in [false, true] {
                    let label = "\(choice) \(kind) identityBound=\(identityBound)"
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    switch kind {
                    case "file":
                        try put(f.source + "/item", "source-data")
                        XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                        XCTAssertEqual(setxattr(f.source + "/item", "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0, label)
                    case "empty":
                        try put(f.source + "/item", "")
                    case "folder":
                        try makeSmallTree(at: f.source + "/item")
                    default:
                        XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0, label)
                    }
                    if choice == "keepBoth" {
                        try put(f.target + "/item", "occupied-data")
                    }
                    let rootBefore = try treeState(f.root.path)
                    let sourceCopied = try treeState(f.source + "/item", .copied)
                    let occupiedBefore = choice == "keepBoth" ? try treeState(f.target + "/item") : nil
                    let expectedSources: [FileObjectIdentity]? = identityBound
                        ? [try FileObjectIdentity.capture(at: f.url("source/item"))] : nil
                    let expectedTarget: FileObjectIdentity? = identityBound
                        ? try FileObjectIdentity.capture(at: f.url("target")) : nil

                    if kind == "link" && identityBound {
                        let asks = StepLog()
                        let error = await f.error {
                            if choice == "keepBoth" {
                                try await f.move([f.url("source/item")],
                                                 expectedSourceIdentities: expectedSources,
                                                 expectedTargetIdentity: expectedTarget,
                                                 resolveConflict: { source, destination in
                                                     asks.add(source.lastPathComponent, destination.lastPathComponent)
                                                     return CopyConflictDecision(choice: .keepBoth)
                                                 })
                            } else {
                                try await f.move([f.url("source/item")],
                                                 expectedSourceIdentities: expectedSources,
                                                 expectedTargetIdentity: expectedTarget)
                            }
                        }
                        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), label)
                        XCTAssertEqual(asks.steps.count, 0, label)
                        XCTAssertFalse(f.history.canUndo, label)
                        XCTAssertEqual(try treeState(f.root.path), rootBefore, label)
                    } else {
                        if choice == "keepBoth" {
                            try await f.move([f.url("source/item")],
                                             expectedSourceIdentities: expectedSources,
                                             expectedTargetIdentity: expectedTarget,
                                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth) })
                        } else {
                            try await f.move([f.url("source/item")],
                                             expectedSourceIdentities: expectedSources,
                                             expectedTargetIdentity: expectedTarget)
                        }
                        XCTAssertTrue(f.history.canUndo, label)
                        let flushStart = f.flushLog.steps.count
                        let removeStart = f.removeLog.steps.count
                        let destName = choice == "free" ? "item" : "item (2)"

                        let (error, progress, _) = try await f.runUndo()
                        XCTAssertNil(error, "\(label): \(text(error))")
                        XCTAssertEqual(progress.completed.map(plain), [plain(f.url("target/" + destName))], label)
                        XCTAssertNil(progress.attempted, label)
                        XCTAssertEqual(f.trashLog.steps, [], label)
                        XCTAssertGreaterThan(f.flushLog.steps.count, flushStart, label)
                        let undoRemovals = Array(f.removeLog.steps.dropFirst(removeStart))
                        if kind == "folder" {
                            XCTAssertEqual(undoRemovals.count, 6, "\(label): \(undoRemovals)")
                            XCTAssertEqual(undoRemovals.last, "\(destName) \(AT_REMOVEDIR)", label)
                        } else {
                            XCTAssertEqual(undoRemovals, ["\(destName) 0"], label)
                        }
                        if choice == "free" {
                            XCTAssertEqual(try listedNames(atPath: f.target), [], label)
                        } else {
                            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                            XCTAssertEqual(try treeState(f.target + "/item"), occupiedBefore, label)
                        }
                        XCTAssertEqual(try listedNames(atPath: f.source), ["item"], label)
                        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied, label)
                        if kind == "file" {
                            let attrs = attributes(f.source + "/item")
                            XCTAssertEqual(attrs["com.apple.quarantine"], Data(quarantine.utf8), label)
                            XCTAssertEqual(attrs["com.example.rc"], Data("val".utf8), label)
                        }
                    }
                }
            }
        }
    }

    /// Twelfth Audit point 7 (U2a): mixed batches on free name and Keep Both, reversed order, monotonic progress.
    func testVolumeUndoMixedBatchesAndProgress() async throws {
        // 1. Free name: [same/local, source/folder (makeSmallTree), source/file]
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/local", "local-data")
            try makeSmallTree(at: f.source + "/folder")
            try put(f.source + "/file", "remote-data")
            let localRemoval = try treeState(f.same + "/local", .removal)
            let folderCopied = try treeState(f.source + "/folder", .copied)
            let fileCopied = try treeState(f.source + "/file", .copied)

            try await f.move([f.url("same/local"), f.url("source/folder"), f.url("source/file")])
            XCTAssertTrue(f.history.canUndo)

            let (error, progress, reports) = try await f.runUndo()
            XCTAssertNil(error, text(error))
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(progress.completed.map(plain), [
                plain(f.url("target/file")),
                plain(f.url("target/folder")),
                plain(f.url("target/local"))
            ])
            XCTAssertFalse(reports.isEmpty)
            var previous = 0
            for (idx, report) in reports.enumerated() {
                XCTAssertGreaterThanOrEqual(report.0, previous)
                XCTAssertLessThanOrEqual(report.0, report.1)
                XCTAssertEqual(report.1, progress.total)
                if idx + 1 < reports.count {
                    XCTAssertLessThan(report.0, report.1, "100% must not arrive before the last report")
                }
                previous = report.0
            }
            XCTAssertEqual(reports.last?.0, reports.last?.1)
            XCTAssertEqual(f.trashLog.steps, [])
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try listedNames(atPath: f.same), ["local"])
            XCTAssertEqual(try listedNames(atPath: f.source).sorted(), ["file", "folder"])
            XCTAssertEqual(try treeState(f.same + "/local", .removal), localRemoval)
            XCTAssertEqual(try treeState(f.source + "/folder", .copied), folderCopied)
            XCTAssertEqual(try treeState(f.source + "/file", .copied), fileCopied)
        }

        // 2. Keep Both: [same/a, source/b, source/c], all targets occupied
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/a", "same-a")
            try put(f.source + "/b", "src-b")
            try put(f.source + "/c", "src-c")
            try put(f.target + "/a", "occ-a")
            try put(f.target + "/b", "occ-b")
            try put(f.target + "/c", "occ-c")
            let aRemoval = try treeState(f.same + "/a", .removal)
            let bCopied = try treeState(f.source + "/b", .copied)
            let cCopied = try treeState(f.source + "/c", .copied)
            let occA = try treeState(f.target + "/a")
            let occB = try treeState(f.target + "/b")
            let occC = try treeState(f.target + "/c")

            try await f.move([f.url("same/a"), f.url("source/b"), f.url("source/c")],
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .keepBoth, applyToRemaining: true) })
            XCTAssertTrue(f.history.canUndo)

            let (error, progress, reports) = try await f.runUndo()
            XCTAssertNil(error, text(error))
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(progress.completed.map(plain), [
                plain(f.url("target/c (2)")),
                plain(f.url("target/b (2)")),
                plain(f.url("target/a (2)"))
            ])
            XCTAssertFalse(reports.isEmpty)
            var previous = 0
            for (idx, report) in reports.enumerated() {
                XCTAssertGreaterThanOrEqual(report.0, previous)
                XCTAssertLessThanOrEqual(report.0, report.1)
                XCTAssertEqual(report.1, progress.total)
                if idx + 1 < reports.count {
                    XCTAssertLessThan(report.0, report.1, "100% must not arrive before the last report")
                }
                previous = report.0
            }
            XCTAssertEqual(f.trashLog.steps, [])
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b", "c"])
            XCTAssertEqual(try treeState(f.target + "/a"), occA)
            XCTAssertEqual(try treeState(f.target + "/b"), occB)
            XCTAssertEqual(try treeState(f.target + "/c"), occC)
            XCTAssertEqual(try listedNames(atPath: f.same), ["a"])
            XCTAssertEqual(try listedNames(atPath: f.source).sorted(), ["b", "c"])
            XCTAssertEqual(try treeState(f.same + "/a", .removal), aRemoval)
            XCTAssertEqual(try treeState(f.source + "/b", .copied), bCopied)
            XCTAssertEqual(try treeState(f.source + "/c", .copied), cCopied)
        }
    }

    /// Twelfth Audit point 7 (U2p) and point 8 (UN2): Undo of a single folder reports exactly `[(1, 7), (7, 7)]`.
    func testVolumeUndoFolderProgressReports() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try makeSmallTree(at: f.source + "/folder")
        let before = try treeState(f.source + "/folder", .copied)

        try await f.move([f.url("source/folder")])
        XCTAssertTrue(f.history.canUndo)

        let (error, progress, reports) = try await f.runUndo()
        XCTAssertNil(error, text(error))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(reports.map { "\($0.0)/\($0.1)" }, ["1/7", "7/7"])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try listedNames(atPath: f.source), ["folder"])
        XCTAssertEqual(try treeState(f.source + "/folder", .copied), before)
    }

    /// Twelfth Audit point 7 (U2b): Undo of 300 small files under a 256 file-descriptor limit.
    func testVolumeUndo300SmallFilesUnder256DescriptorLimit() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        var sources: [URL] = []
        for i in 0..<300 {
            let name = String(format: "f%03d", i)
            try put(f.source + "/" + name, "v\(i)")
            sources.append(f.url("source/" + name))
        }
        let before = try treeState(f.source, .copied).filter { !$0.key.isEmpty }
        XCTAssertEqual(before.count, 300)
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        var limited = original
        limited.rlim_cur = min(original.rlim_cur, 256)
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &limited), 0)
        defer { _ = setrlimit(RLIMIT_NOFILE, &original) }

        try await f.move(sources)
        XCTAssertTrue(f.history.canUndo)
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertNil(error, text(error))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(progress.completed.count, 300)
        XCTAssertEqual(f.removeLog.steps.count - removeStart, 300)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try treeState(f.source, .copied).filter { !$0.key.isEmpty }, before)
    }

    /// Twelfth Audit point 7 (U4a) and point 8 (UN4): Phase 1 refuses a replaced `source` folder before any change.
    func testVolumeUndoPhase1RefusesReplacedSourceFolder() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try await f.move([f.url("same/a"), f.url("source/b")])
        XCTAssertTrue(f.history.canUndo)

        let oldSource = f.root.path + "/source-old"
        XCTAssertEqual(rename(f.source, oldSource), 0)
        XCTAssertEqual(mkdir(f.source, 0o755), 0)
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source"))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U4b): Phase 1 refuses a replaced `target` folder when `a` and `b` were moved into it.
    func testVolumeUndoPhase1RefusesReplacedTargetFolder() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try await f.move([f.url("same/a"), f.url("source/b")])
        XCTAssertTrue(f.history.canUndo)

        let oldTarget = f.root.path + "/target-old"
        XCTAssertEqual(rename(f.target, oldTarget), 0)
        XCTAssertEqual(mkdir(f.target, 0o755), 0)
        XCTAssertEqual(rename(oldTarget + "/a", f.target + "/a"), 0)
        XCTAssertEqual(rename(oldTarget + "/b", f.target + "/b"), 0)
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("target"))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U4c): Phase 1 refuses an occupied `source/b` before any change.
    func testVolumeUndoPhase1RefusesOccupiedSource() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try await f.move([f.url("same/a"), f.url("source/b")])
        XCTAssertTrue(f.history.canUndo)

        try put(f.source + "/b", "foreign")
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.destinationExists(f.url("source/b"))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U4d): Phase 1 refuses a modified `target/b` before any change.
    func testVolumeUndoPhase1RefusesChangedDestination() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try await f.move([f.url("same/a"), f.url("source/b")])
        XCTAssertTrue(f.history.canUndo)

        try append("x", to: f.target + "/b")
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("target/b"))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U4e): Phase 1 refuses locked `target/b` and locked nested `target/b/file`; second Undo succeeds after unlock.
    func testVolumeUndoPhase1RefusesLockedDestinationAndNestedFile() async throws {
        // 1. Locked root file target/b
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/a", "same-a")
            try put(f.source + "/b", "src-b")
            let aRemoval = try treeState(f.same + "/a", .removal)
            let bCopied = try treeState(f.source + "/b", .copied)
            try await f.move([f.url("same/a"), f.url("source/b")])
            XCTAssertTrue(f.history.canUndo)

            let locked = f.target + "/b"
            XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(locked, 0) }
            let rootBeforeUndo = try treeState(f.root.path)
            let flushStart = f.flushLog.steps.count
            let removeStart = f.removeLog.steps.count

            let (error, progress, _) = try await f.runUndo()
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("target/b"), EPERM)))
            XCTAssertEqual(progress.completed, [])
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(f.flushLog.steps.count, flushStart)
            XCTAssertEqual(f.removeLog.steps.count, removeStart)
            XCTAssertEqual(f.trashLog.steps, [])
            XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)

            XCTAssertEqual(chflags(locked, 0), 0)
            f.restoreLastUndo()
            let (secondError, secondProgress, _) = try await f.runUndo()
            XCTAssertNil(secondError, text(secondError))
            XCTAssertNil(secondProgress.attempted)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.same + "/a", .removal), aRemoval)
            XCTAssertEqual(try treeState(f.source + "/b", .copied), bCopied)
        }

        // 2. Locked nested file target/b/file inside folder (passes requireUnlocked on root, caught by VerifiedTree(requiresRemoval: true))
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/a", "same-a")
            try makeSmallTree(at: f.source + "/b")
            let aRemoval = try treeState(f.same + "/a", .removal)
            let bCopied = try treeState(f.source + "/b", .copied)
            try await f.move([f.url("same/a"), f.url("source/b")])
            XCTAssertTrue(f.history.canUndo)

            let locked = f.target + "/b/file"
            XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
            defer { _ = chflags(locked, 0) }
            let rootBeforeUndo = try treeState(f.root.path)
            let flushStart = f.flushLog.steps.count
            let removeStart = f.removeLog.steps.count

            let (error, progress, _) = try await f.runUndo()
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("target/b/file"), EPERM)))
            XCTAssertEqual(progress.completed, [])
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(f.flushLog.steps.count, flushStart)
            XCTAssertEqual(f.removeLog.steps.count, removeStart)
            XCTAssertEqual(f.trashLog.steps, [])
            XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)

            XCTAssertEqual(chflags(locked, 0), 0)
            f.restoreLastUndo()
            let (secondError, secondProgress, _) = try await f.runUndo()
            XCTAssertNil(secondError, text(secondError))
            XCTAssertNil(secondProgress.attempted)
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.same + "/a", .removal), aRemoval)
            XCTAssertEqual(try treeState(f.source + "/b", .copied), bCopied)
        }
    }

    /// Twelfth Audit point 7 (U4f): Phase 1 refuses a switched `sourceLink` before any change.
    func testVolumeUndoPhase1RefusesSwitchedSourceLink() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let sourceLink = f.root.path + "/sourceLink"
        let targetLink = f.root.path + "/targetLink"
        let otherSource = f.root.path + "/otherSource"
        XCTAssertEqual(mkdir(otherSource, 0o755), 0)
        XCTAssertEqual(symlink(f.source, sourceLink), 0)
        XCTAssertEqual(symlink(f.target, targetLink), 0)
        f.extraCrossSources = [sourceLink]
        f.extraCrossTargets = [targetLink]

        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try await f.move([f.url("same/a"), URL(exactPath: sourceLink + "/b")], to: URL(exactPath: targetLink))
        XCTAssertTrue(f.history.canUndo)

        XCTAssertEqual(unlink(sourceLink), 0)
        XCTAssertEqual(symlink(otherSource, sourceLink), 0)
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: sourceLink))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U5a1) and point 8 (UN3): cancellation at `beforeVolumeUndoFinishing` cleanly discards S and clears `attempted`.
    func testVolumeUndoCancelAtBeforeVolumeUndoFinishingClearsAttempted() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "beforeVolumeUndoFinishing", hooked.claim() else { return }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try put(f.source + "/item", "u5a1-data")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        try await f.move([f.url("source/item")])
        XCTAssertTrue(f.history.canUndo)
        let targetExact = try treeState(f.target + "/item")

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertTrue(error is CancellationError, text(error))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try treeState(f.target + "/item"), targetExact)

        inUndo.set(false)
        f.restoreLastUndo()
        let (secondError, secondProgress, _) = try await f.runUndo()
        XCTAssertNil(secondError, text(secondError))
        XCTAssertNil(secondProgress.attempted)
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
    }

    /// Twelfth Audit point 7 (U5a2): Phase 2 clean discard on cancel in `beforeVolumeUndoCopy`, `flushHook` EIO, first `removeHook` EIO, and 2-item batch cancel.
    func testVolumeUndoPhase2CleanDiscardOnErrorsAndCancel() async throws {
        // 1. Cancel in beforeVolumeUndoCopy
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "beforeVolumeUndoCopy", hooked.claim() else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }
            try put(f.source + "/item", "u5a2-copy")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            try await f.move([f.url("source/item")])
            let targetExact = try treeState(f.target + "/item")
            let flushStart = f.flushLog.steps.count
            let removeStart = f.removeLog.steps.count

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(progress.completed, [])
            XCTAssertEqual(f.flushLog.steps.count, flushStart)
            XCTAssertEqual(f.removeLog.steps.count, removeStart)
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try treeState(f.target + "/item"), targetExact)

            inUndo.set(false)
            f.restoreLastUndo()
            let (secondError, _, _) = try await f.runUndo()
            XCTAssertNil(secondError, text(secondError))
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        }

        // 2. flushHook returns EIO
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            f.flushHook = { _, _ in
                guard inUndo.value == true, hooked.claim() else { return nil }
                return EIO
            }
            try put(f.source + "/item", "u5a2-flush")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            try await f.move([f.url("source/item")])
            let targetExact = try treeState(f.target + "/item")

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.writeFailed(f.url("source"), EIO)))
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(progress.completed, [])
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try treeState(f.target + "/item"), targetExact)

            inUndo.set(false)
            f.restoreLastUndo()
            let (secondError, _, _) = try await f.runUndo()
            XCTAssertNil(secondError, text(secondError))
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        }

        // 3. First removeHook in Undo returns EIO once (item remains, S is cleaned up)
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            f.removeHook = { _, _, _, _ in
                guard inUndo.value == true, hooked.claim() else { return nil }
                return EIO
            }
            try put(f.source + "/item", "u5a2-remove")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            try await f.move([f.url("source/item")])
            let targetExact = try treeState(f.target + "/item")

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("target/item"), EIO)))
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(progress.completed, [])
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try treeState(f.target + "/item"), targetExact)

            inUndo.set(false)
            f.restoreLastUndo()
            let (secondError, _, _) = try await f.runUndo()
            XCTAssertNil(secondError, text(secondError))
            XCTAssertEqual(try listedNames(atPath: f.target), [])
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        }

        // 4. Two-item batch [source/a, same/b]: cancel on second processed item (source/a) after same/b is returned
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "beforeVolumeUndoFinishing", hooked.claim() else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }
            try put(f.source + "/a", "src-a")
            try put(f.same + "/b", "same-b")
            let bRemoval = try treeState(f.same + "/b", .removal)
            try await f.move([f.url("source/a"), f.url("same/b")])
            let aTargetExact = try treeState(f.target + "/a")

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed)
            XCTAssertTrue(error is CancellationError, text(error))
            XCTAssertEqual(progress.completed.map(plain), [plain(f.url("target/b"))])
            XCTAssertNil(progress.attempted)
            XCTAssertEqual(f.trashLog.steps, [])
            XCTAssertEqual(try listedNames(atPath: f.same), ["b"])
            XCTAssertEqual(try treeState(f.same + "/b", .removal), bRemoval)
            XCTAssertEqual(try listedNames(atPath: f.source), [])
            XCTAssertEqual(try listedNames(atPath: f.target), ["a"])
            XCTAssertEqual(try treeState(f.target + "/a"), aTargetExact)
        }
    }

    /// Twelfth Audit point 7 (U5x): mid-copy cancellation via `undoDirectly` on a 16 MiB file with real data.
    func testVolumeUndoMidCopyCancelViaUndoDirectly() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let filePath = f.target + "/item"
        let chunk = Data(repeating: 0x5A, count: 1024 * 1024)
        let fd = open(filePath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        for _ in 0..<16 {
            chunk.withUnsafeBytes { bytes in
                XCTAssertEqual(write(fd, bytes.baseAddress, bytes.count), bytes.count)
            }
        }
        close(fd)
        let targetExact = try treeState(filePath)
        let snapshot = try FileTreeSnapshot.capture(at: f.url("target/item"))
        let folders = (
            source: try FileObjectIdentity.capture(at: f.url("source")),
            target: try FileObjectIdentity.capture(at: f.url("target"))
        )
        let item = MovedFileOperationItem(
            source: f.url("source/item"),
            destination: f.url("target/item"),
            snapshot: snapshot,
            folders: folders,
            isVolumeMove: true
        )
        let discards = StepLog()
        let error = await f.undoDirectly(
            item,
            beforeWrite: { withUnsafeCurrentTask { $0?.cancel() } },
            onCleanDiscard: { discards.add("discard", "") }
        )
        XCTAssertTrue(error is CancellationError, text(error))
        XCTAssertEqual(discards.steps.count, 1)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(f.removeLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try treeState(filePath), targetExact)
    }

    /// Twelfth Audit point 7 (U5b): cancellation after `afterVolumeUndoFinishing` completes the item and `finish` throws `CancellationError`.
    func testVolumeUndoCancelAfterFinishingCompletesItem() async throws {
        for point in ["afterVolumeUndoFinishing", "removeHook"] {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            if point == "afterVolumeUndoFinishing" {
                f.fault = { event, _, _ in
                    guard inUndo.value == true, event == "afterVolumeUndoFinishing", hooked.claim() else { return }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            } else {
                f.removeHook = { _, _, _, _ in
                    if inUndo.value == true, hooked.claim() {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return nil
                }
            }
            try put(f.source + "/item", "u5b-data")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            try await f.move([f.url("source/item")])
            XCTAssertTrue(f.history.canUndo, point)

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, point)
            XCTAssertTrue(error is CancellationError, "\(point): \(text(error))")
            XCTAssertEqual(progress.completed.map(plain), [plain(f.url("target/item"))], point)
            XCTAssertNil(progress.attempted, point)
            XCTAssertEqual(f.trashLog.steps, [], point)
            XCTAssertEqual(try listedNames(atPath: f.target), [], point)
            XCTAssertEqual(try listedNames(atPath: f.source), ["item"], point)
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied, point)
        }
    }

    /// Twelfth Audit point 7 (U5c): modifying S before cancellation in `beforeVolumeUndoFinishing` refuses cleanup and reports `.rollbackFailed`.
    func testVolumeUndoUncleanDiscardWhenCopyChangedBeforeCancel() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let sourceItem = f.source + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "beforeVolumeUndoFinishing", hooked.claim() else { return }
            try append("extra", to: sourceItem)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try put(sourceItem, "u5c-data")
        try await f.move([f.url("source/item")])
        let targetExact = try treeState(f.target + "/item")

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertFalse(error is CancellationError, text(error))
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(failure, affected: [sourceItem, f.target + "/item"], uncertain: [], text(error))
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try String(contentsOfFile: sourceItem, encoding: .utf8), "u5c-dataextra")
        XCTAssertEqual(try treeState(f.target + "/item"), targetExact)
    }

    /// Twelfth Audit point 7 (U5d) and point 8 (UN6): modifying S in `afterVolumeUndoFinishing` refuses removing D.
    func testVolumeUndoRefusesRemoveWhenCopyChangedAfterFinishing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let sourceItem = f.source + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "afterVolumeUndoFinishing", hooked.claim() else { return }
            try append("extra", to: sourceItem)
        }
        try put(sourceItem, "u5d-data")
        try await f.move([f.url("source/item")])
        let targetExact = try treeState(f.target + "/item")
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(failure, affected: [sourceItem, f.target + "/item"], uncertain: [], text(error))
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.target + "/item"), targetExact)
        XCTAssertEqual(try String(contentsOfFile: sourceItem, encoding: .utf8), "u5d-dataextra")
    }

    /// Twelfth Audit point 7 (U5e): partial removal of folder D leaves complete S untouched and marks D uncertain.
    func testVolumeUndoPartialFolderRemovalLeavesCompleteSource() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let undoRemoves = StepLog()
        let hooked = OnceFlag()
        f.removeHook = { _, _, name, _ in
            guard inUndo.value == true else { return nil }
            let n = undoRemoves.add(name, name)
            if n == 2, hooked.claim() { return EIO }
            return nil
        }
        try makeSmallTree(at: f.source + "/item")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        try await f.move([f.url("source/item")])
        XCTAssertTrue(f.history.canUndo)

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(undoRemoves.steps.count, 2)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(failure, affected: [f.source + "/item", f.target + "/item"], uncertain: [f.target + "/item"], text(error))
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        let remaining = try listedNames(atPath: f.target + "/item")
        XCTAssertFalse(remaining.contains("empty"))
        XCTAssertTrue(remaining.contains("file"))
    }

    /// Twelfth Audit point 7 (E1) and point 8 (UN8): modifying D in `afterVolumeUndoFinishing` refuses deleting S and reports both places certain.
    func testVolumeUndoRefusesDiscardWhenDestinationChangedAfterFinishing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let targetItem = f.target + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "afterVolumeUndoFinishing", hooked.claim() else { return }
            try append("new-user-data", to: targetItem)
        }
        try put(f.source + "/item", "e1-data")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        try await f.move([f.url("source/item")])
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(failure, affected: [f.source + "/item", targetItem], uncertain: [], text(error))
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "e1-datanew-user-data")
    }

    /// Twelfth Audit point 7 (E4): modifying D in `beforeVolumeUndoCopy` stops before creating S and clears `attempted`.
    func testVolumeUndoRefusesCopyWhenDestinationChangedBeforeCopy() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let targetItem = f.target + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "beforeVolumeUndoCopy", hooked.claim() else { return }
            try append("changed", to: targetItem)
        }
        try put(f.source + "/item", "e4-data")
        try await f.move([f.url("source/item")])
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.copySourceChanged(f.url("target/item"))))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "e4-datachanged")
    }

    /// Twelfth Audit point 7 (C1): switching `sourceLink` or `targetLink` in `beforeVolumeUndoCopy` refuses Undo with no new log entries.
    func testVolumeUndoRefusesSwitchedLinksBeforeCopy() async throws {
        for switchesTarget in [false, true] {
            let label = "switchesTarget=\(switchesTarget)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let sourceLink = f.root.path + "/sourceLink"
            let targetLink = f.root.path + "/targetLink"
            let otherFolder = f.root.path + "/other"
            XCTAssertEqual(mkdir(otherFolder, 0o755), 0, label)
            try put(otherFolder + "/foreign", "untouched")
            XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
            XCTAssertEqual(symlink(f.target, targetLink), 0, label)
            f.extraCrossSources = [sourceLink]
            f.extraCrossTargets = [targetLink]

            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            let linkToSwitch = switchesTarget ? targetLink : sourceLink
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "beforeVolumeUndoCopy", hooked.claim() else { return }
                XCTAssertEqual(unlink(linkToSwitch), 0)
                XCTAssertEqual(symlink(otherFolder, linkToSwitch), 0)
            }
            try put(f.source + "/item", "c1-data")
            try await f.move([URL(exactPath: sourceLink + "/item")], to: URL(exactPath: targetLink))
            XCTAssertTrue(f.history.canUndo, label)
            let targetExact = try treeState(f.target + "/item")
            let otherBefore = try treeState(otherFolder)
            let flushStart = f.flushLog.steps.count
            let removeStart = f.removeLog.steps.count

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, label)
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: linkToSwitch))), label)
            XCTAssertNil(progress.attempted, label)
            XCTAssertEqual(progress.completed, [], label)
            XCTAssertEqual(f.flushLog.steps.count, flushStart, label)
            XCTAssertEqual(f.removeLog.steps.count, removeStart, label)
            XCTAssertEqual(f.trashLog.steps, [], label)
            XCTAssertEqual(try listedNames(atPath: f.source), [], label)
            XCTAssertEqual(try treeState(f.target + "/item"), targetExact, label)
            XCTAssertEqual(try treeState(otherFolder), otherBefore, label)
        }
    }

    /// Twelfth Audit point 7 (C2) and point 8 (UN9): switching `sourceLink` or `targetLink` in `beforeVolumeUndoFinishing` cleanly discards S.
    func testVolumeUndoRefusesSwitchedLinksBeforeFinishing() async throws {
        for switchesTarget in [false, true] {
            let label = "switchesTarget=\(switchesTarget)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let sourceLink = f.root.path + "/sourceLink"
            let targetLink = f.root.path + "/targetLink"
            let otherFolder = f.root.path + "/other"
            XCTAssertEqual(mkdir(otherFolder, 0o755), 0, label)
            try put(otherFolder + "/foreign", "untouched")
            XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
            XCTAssertEqual(symlink(f.target, targetLink), 0, label)
            f.extraCrossSources = [sourceLink]
            f.extraCrossTargets = [targetLink]

            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            let linkToSwitch = switchesTarget ? targetLink : sourceLink
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "beforeVolumeUndoFinishing", hooked.claim() else { return }
                XCTAssertEqual(unlink(linkToSwitch), 0)
                XCTAssertEqual(symlink(otherFolder, linkToSwitch), 0)
            }
            try put(f.source + "/item", "c2-data")
            try await f.move([URL(exactPath: sourceLink + "/item")], to: URL(exactPath: targetLink))
            XCTAssertTrue(f.history.canUndo, label)
            let targetExact = try treeState(f.target + "/item")
            let otherBefore = try treeState(otherFolder)

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, label)
            XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(URL(exactPath: linkToSwitch))), label)
            XCTAssertNil(progress.attempted, label)
            XCTAssertEqual(progress.completed, [], label)
            XCTAssertEqual(f.trashLog.steps, [], label)
            XCTAssertEqual(try listedNames(atPath: f.source), [], label)
            XCTAssertEqual(try treeState(f.target + "/item"), targetExact, label)
            XCTAssertEqual(try treeState(otherFolder), otherBefore, label)
        }
    }

    /// Twelfth Audit point 7 (U6e): free-name move and Undo through leaf and intermediate symlinks.
    func testVolumeUndoFreeDestinationThroughSymlinks() async throws {
        for isIntermediate in [false, true] {
            let label = "isIntermediate=\(isIntermediate)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let sourceDir: String
            let targetDir: String
            let sourceLink: String
            let targetLink: String
            if isIntermediate {
                XCTAssertEqual(mkdir(f.source + "/sub", 0o755), 0, label)
                XCTAssertEqual(mkdir(f.target + "/sub", 0o755), 0, label)
                sourceLink = f.root.path + "/sourceMid"
                targetLink = f.root.path + "/targetMid"
                XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
                XCTAssertEqual(symlink(f.target, targetLink), 0, label)
                sourceDir = sourceLink + "/sub"
                targetDir = targetLink + "/sub"
            } else {
                sourceLink = f.root.path + "/sourceLink"
                targetLink = f.root.path + "/targetLink"
                XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
                XCTAssertEqual(symlink(f.target, targetLink), 0, label)
                sourceDir = sourceLink
                targetDir = targetLink
            }
            let realSourceDir = isIntermediate ? f.source + "/sub" : f.source
            let realTargetDir = isIntermediate ? f.target + "/sub" : f.target
            f.extraCrossSources = [sourceDir]
            f.extraCrossTargets = [targetDir]

            try put(realSourceDir + "/file", "via-link")
            try makeSmallTree(at: realSourceDir + "/folder")
            let fileBefore = try treeState(realSourceDir + "/file", .copied)
            let folderBefore = try treeState(realSourceDir + "/folder", .copied)
            let sourceLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink)
            let targetLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: targetLink)

            try await f.move([URL(exactPath: sourceDir + "/file"), URL(exactPath: sourceDir + "/folder")],
                             to: URL(exactPath: targetDir))
            XCTAssertTrue(f.history.canUndo, label)

            let (error, progress, _) = try await f.runUndo()
            XCTAssertNil(error, "\(label): \(text(error))")
            XCTAssertNil(progress.attempted, label)
            XCTAssertEqual(progress.completed.map(plain), [
                plain(targetDir + "/folder"),
                plain(targetDir + "/file")
            ], label)
            XCTAssertEqual(f.trashLog.steps, [], label)
            XCTAssertEqual(try listedNames(atPath: realTargetDir), [], label)
            XCTAssertEqual(try listedNames(atPath: realSourceDir).sorted(), ["file", "folder"], label)
            XCTAssertEqual(try treeState(realSourceDir + "/file", .copied), fileBefore, label)
            XCTAssertEqual(try treeState(realSourceDir + "/folder", .copied), folderBefore, label)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink), sourceLinkBefore, label)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: targetLink), targetLinkBefore, label)
        }
    }

    // MARK: G2c-2 Undo of cross-volume Replace

    /// Twelfth Audit point 7 (U3): Undo of cross-volume Replace across `.atomic`, `.hfs`, and `.fat` modes,
    /// all 4 source kinds and both target kinds (24 combinations; 2 `link + .fat` refused during move, 22 undone).
    func testVolumeUndoReplaceKindsInAllModes() async throws {
        let modes: [CrossVolumeFixture.ExchangeMode] = [.atomic, .hfs, .fat]
        let sourceKinds = ["file", "empty", "folder", "link"]
        let targetKinds = ["file", "folder"]
        for mode in modes {
            for sourceKind in sourceKinds {
                for targetKind in targetKinds {
                    let label = "mode=\(mode.rawValue) src=\(sourceKind) dst=\(targetKind)"
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    f.exchangeMode = mode
                    f.useIsolatedTrash = true
                    switch sourceKind {
                    case "file":
                        try put(f.source + "/item", "source-data")
                        XCTAssertEqual(setxattr(f.source + "/item", "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0, label)
                        XCTAssertEqual(setxattr(f.source + "/item", "com.example.rc", "val", 3, 0, 0), 0, label)
                    case "empty":
                        try put(f.source + "/item", "")
                    case "folder":
                        try makeSmallTree(at: f.source + "/item")
                    default:
                        XCTAssertEqual(symlink("missing/target", f.source + "/item"), 0, label)
                    }
                    if targetKind == "file" {
                        try put(f.target + "/item", "occupied-data")
                        XCTAssertEqual(setxattr(f.target + "/item", "com.example.orig", "orig", 4, 0, 0), 0, label)
                    } else {
                        try makeSmallTree(at: f.target + "/item")
                    }
                    let rootRemoval = try treeState(f.root.path, .removal)
                    let sourceCopied = try treeState(f.source + "/item", .copied)
                    let occupiedRemoval = try treeState(f.target + "/item", .removal)
                    let occupiedCopied = try treeState(f.target + "/item", .copied)
                    let asks = StepLog()

                    if sourceKind == "link" && mode == .fat {
                        let error = await f.error {
                            try await f.move([f.url("source/item")], resolveConflict: { src, dst in
                                asks.add(src.lastPathComponent, dst.lastPathComponent)
                                return CopyConflictDecision(choice: .replace)
                            })
                        }
                        XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), ENOTSUP)), label)
                        XCTAssertEqual(asks.steps.count, 1, label)
                        XCTAssertFalse(f.history.canUndo, label)
                        XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                        XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                        XCTAssertEqual(f.trashLog.steps, [], label)
                        XCTAssertEqual(try treeState(f.root.path, .removal), rootRemoval, label)
                    } else {
                        try await f.move([f.url("source/item")], resolveConflict: { src, dst in
                            asks.add(src.lastPathComponent, dst.lastPathComponent)
                            return CopyConflictDecision(choice: .replace)
                        })
                        XCTAssertEqual(asks.steps.count, 1, label)
                        XCTAssertTrue(f.history.canUndo, label)
                        XCTAssertEqual(try listedNames(atPath: f.trash), ["item"], label)
                        let trashStart = f.trashLog.steps.count
                        let flushStart = f.flushLog.steps.count
                        let removeStart = f.removeLog.steps.count

                        let (error, progress, _) = try await f.runUndo()
                        XCTAssertNil(error, "\(label): \(text(error))")
                        XCTAssertEqual(progress.completed.map(plain), [plain(f.url("target/item"))], label)
                        XCTAssertNil(progress.attempted, label)
                        XCTAssertEqual(f.trashLog.steps.count, trashStart, label)
                        XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
                        XCTAssertGreaterThan(f.flushLog.steps.count, flushStart, label)
                        XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
                        XCTAssertEqual(try listedNames(atPath: f.source), ["item"], label)
                        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied, label)
                        if sourceKind == "file" {
                            let attrs = attributes(f.source + "/item")
                            XCTAssertEqual(attrs["com.apple.quarantine"], Data(quarantine.utf8), label)
                            XCTAssertEqual(attrs["com.example.rc"], Data("val".utf8), label)
                        }
                        if mode == .fat && targetKind == "file" {
                            XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied, label)
                        } else {
                            XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval, label)
                        }
                        let undoRemovals = Array(f.removeLog.steps.dropFirst(removeStart))
                        if sourceKind == "folder" {
                            XCTAssertEqual(undoRemovals.count, 6, "\(label): \(undoRemovals)")
                            XCTAssertEqual(undoRemovals.last, "copy \(AT_REMOVEDIR)", label)
                        } else {
                            XCTAssertEqual(undoRemovals, ["copy 0"], label)
                        }
                    }
                }
            }
        }
    }

    /// Twelfth Audit point 7 (U2r): mixed batch `[same/a, source/b, source/c]` with Replace and Undo in reversed order.
    func testVolumeUndoMixedBatchReplaceAndProgress() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try put(f.source + "/c", "src-c")
        try put(f.target + "/a", "occ-a")
        try put(f.target + "/b", "occ-b")
        try put(f.target + "/c", "occ-c")
        let aRemoval = try treeState(f.same + "/a", .removal)
        let bCopied = try treeState(f.source + "/b", .copied)
        let cCopied = try treeState(f.source + "/c", .copied)
        let occARemoval = try treeState(f.target + "/a", .removal)
        let occBRemoval = try treeState(f.target + "/b", .removal)
        let occCRemoval = try treeState(f.target + "/c", .removal)

        try await f.move([f.url("same/a"), f.url("source/b"), f.url("source/c")],
                         resolveConflict: { _, _ in CopyConflictDecision(choice: .replace, applyToRemaining: true) })
        XCTAssertTrue(f.history.canUndo)
        let trashStart = f.trashLog.steps.count
        XCTAssertEqual(trashStart, 3)

        let (error, progress, reports) = try await f.runUndo()
        XCTAssertNil(error, text(error))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(progress.completed.map(plain), [
            plain(f.url("target/c")),
            plain(f.url("target/b")),
            plain(f.url("target/a"))
        ])
        XCTAssertFalse(reports.isEmpty)
        var previous = 0
        for (idx, report) in reports.enumerated() {
            XCTAssertGreaterThanOrEqual(report.0, previous)
            XCTAssertLessThanOrEqual(report.0, report.1)
            XCTAssertEqual(report.1, progress.total)
            if idx + 1 < reports.count {
                XCTAssertLessThan(report.0, report.1, "100% must not arrive before the last report")
            }
            previous = report.0
        }
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try listedNames(atPath: f.same), ["a"])
        XCTAssertEqual(try listedNames(atPath: f.source).sorted(), ["b", "c"])
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b", "c"])
        XCTAssertEqual(try treeState(f.same + "/a", .removal), aRemoval)
        XCTAssertEqual(try treeState(f.source + "/b", .copied), bCopied)
        XCTAssertEqual(try treeState(f.source + "/c", .copied), cCopied)
        XCTAssertEqual(try treeState(f.target + "/a", .removal), occARemoval)
        XCTAssertEqual(try treeState(f.target + "/b", .removal), occBRemoval)
        XCTAssertEqual(try treeState(f.target + "/c", .removal), occCRemoval)
    }

    /// Twelfth Audit point 7 (U4rd): Phase 1 refuses a modified trashed original `trash/b` before any change.
    func testVolumeUndoPhase1RefusesChangedTrashedOriginal() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try put(f.target + "/a", "occ-a")
        try put(f.target + "/b", "occ-b")
        try await f.move([f.url("same/a"), f.url("source/b")],
                         resolveConflict: { _, _ in CopyConflictDecision(choice: .replace, applyToRemaining: true) })
        XCTAssertTrue(f.history.canUndo)

        try append("x", to: f.trash + "/b")
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count
        let trashStart = f.trashLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("trash/b"))))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)
    }

    /// Twelfth Audit point 7 (U4re): Phase 1 refuses a locked trashed original `trash/b`; second Undo succeeds after unlock.
    func testVolumeUndoPhase1RefusesLockedTrashedOriginal() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        try put(f.same + "/a", "same-a")
        try put(f.source + "/b", "src-b")
        try put(f.target + "/a", "occ-a")
        try put(f.target + "/b", "occ-b")
        let aRemoval = try treeState(f.same + "/a", .removal)
        let bCopied = try treeState(f.source + "/b", .copied)
        let occARemoval = try treeState(f.target + "/a", .removal)
        let occBRemoval = try treeState(f.target + "/b", .removal)
        try await f.move([f.url("same/a"), f.url("source/b")],
                         resolveConflict: { _, _ in CopyConflictDecision(choice: .replace, applyToRemaining: true) })
        XCTAssertTrue(f.history.canUndo)

        let locked = f.trash + "/b"
        XCTAssertEqual(chflags(locked, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(locked, 0) }
        let rootBeforeUndo = try treeState(f.root.path)
        let flushStart = f.flushLog.steps.count
        let removeStart = f.removeLog.steps.count
        let trashStart = f.trashLog.steps.count

        let (error, progress, _) = try await f.runUndo()
        XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("trash/b"), EPERM)))
        XCTAssertEqual(progress.completed, [])
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(f.flushLog.steps.count, flushStart)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try treeState(f.root.path), rootBeforeUndo)

        XCTAssertEqual(chflags(locked, 0), 0)
        f.restoreLastUndo()
        let (secondError, secondProgress, _) = try await f.runUndo()
        XCTAssertNil(secondError, text(secondError))
        XCTAssertNil(secondProgress.attempted)
        XCTAssertEqual(secondProgress.completed.map(plain), [plain(f.url("target/b")), plain(f.url("target/a"))])
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try listedNames(atPath: f.same), ["a"])
        XCTAssertEqual(try listedNames(atPath: f.source), ["b"])
        XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b"])
        XCTAssertEqual(try treeState(f.same + "/a", .removal), aRemoval)
        XCTAssertEqual(try treeState(f.source + "/b", .copied), bCopied)
        XCTAssertEqual(try treeState(f.target + "/a", .removal), occARemoval)
        XCTAssertEqual(try treeState(f.target + "/b", .removal), occBRemoval)
    }

    /// Twelfth Audit point 7 (U6a): `setAside` `EIO` before moving `D` cleanly removes `S` and allows retrying Undo.
    func testVolumeUndoReplaceSetAsideErrorCleansUpCopyAndAllowsRetry() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        f.renameExclusivelyHook = { _, _, _, newName in
            guard inUndo.value == true, newName == "copy", hooked.claim() else { return nil }
            return EIO
        }
        try put(f.source + "/item", "u6a-source")
        try put(f.target + "/item", "u6a-orig")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)

        try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        XCTAssertTrue(f.history.canUndo)
        let targetExact = try treeState(f.target + "/item")
        let trashExact = try treeState(f.trash + "/item")
        let trashStart = f.trashLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("target/item"), EIO)))
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try treeState(f.target + "/item"), targetExact)
        XCTAssertEqual(try treeState(f.trash + "/item"), trashExact)

        inUndo.set(false)
        f.restoreLastUndo()
        let (secondError, secondProgress, _) = try await f.runUndo()
        XCTAssertNil(secondError, text(secondError))
        XCTAssertNil(secondProgress.attempted)
        XCTAssertEqual(secondProgress.completed.map(plain), [plain(f.url("target/item"))])
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try listedNames(atPath: f.source), ["item"])
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval)
    }

    /// Twelfth Audit point 7 (U6b) and point 8 (UN7): foreign item added inside `H2/copy` during `removeCopy`
    /// is preserved; `.rollbackFailed` marks `{trash/item, H2/copy}` uncertain in both `.atomic` and `.fat`.
    func testVolumeUndoReplaceForeignItemDuringCopyRemoval() async throws {
        for mode in [CrossVolumeFixture.ExchangeMode.atomic, .fat] {
            let label = "mode=\(mode.rawValue)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.exchangeMode = mode
            f.useIsolatedTrash = true
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            f.removeHook = { _, folder, _, _ in
                guard inUndo.value == true, hooked.claim() else { return nil }
                let fd = openat(folder, "foreign", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
                XCTAssertGreaterThanOrEqual(fd, 0, label)
                if fd >= 0 {
                    let contents = "foreign-data"
                    XCTAssertEqual(write(fd, contents, contents.utf8.count), contents.utf8.count, label)
                    close(fd)
                }
                return nil
            }
            try makeSmallTree(at: f.source + "/item")
            try put(f.target + "/item", "u6b-orig")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            let occupiedRemoval = try treeState(f.target + "/item", .removal)
            let occupiedCopied = try treeState(f.target + "/item", .copied)

            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            XCTAssertTrue(f.history.canUndo, label)
            let trashStart = f.trashLog.steps.count
            let removeStart = f.removeLog.steps.count

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, label)
            XCTAssertEqual(f.removeLog.steps.count - removeStart, 5, label)
            XCTAssertEqual(f.trashLog.steps.count, trashStart, label)
            guard let h2 = try hiddenFolderName(in: f.target, label) else { return }
            let asideCopy = f.target + "/" + h2 + "/copy"
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(label): \(text(error))")
            assertPlaces(
                failure,
                affected: [f.source + "/item", f.target + "/item", f.trash + "/item", asideCopy],
                uncertain: [f.trash + "/item", asideCopy],
                "\(label): \(text(error))"
            )
            XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")), label)
            XCTAssertEqual(progress.completed, [], label)
            if mode == .fat {
                XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied, label)
            } else {
                XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval, label)
            }
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied, label)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
            XCTAssertEqual(try listedNames(atPath: asideCopy), ["foreign"], label)
            XCTAssertEqual(try String(contentsOfFile: asideCopy + "/foreign", encoding: .utf8), "foreign-data", label)
        }
    }

    /// Twelfth Audit point 7 (U6c): moving `S` away in `returnPlaced` refuses removing `H2/copy` and marks `{source/item, trash/item}` uncertain.
    func testVolumeUndoReplaceMovedCopyBeforeCopyRemoval() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let sourceItem = f.source + "/item"
        let gonePath = f.root.path + "/gone"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "returnPlaced", hooked.claim() else { return }
            XCTAssertEqual(rename(sourceItem, gonePath), 0)
        }
        try put(sourceItem, "u6c-source")
        try put(f.target + "/item", "u6c-orig")
        let sourceCopied = try treeState(sourceItem, .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)

        try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        XCTAssertTrue(f.history.canUndo)
        let trashStart = f.trashLog.steps.count
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        guard let h2 = try hiddenFolderName(in: f.target) else { return }
        let asideCopy = f.target + "/" + h2 + "/copy"
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(
            failure,
            affected: [sourceItem, f.target + "/item", f.trash + "/item", asideCopy],
            uncertain: [sourceItem, f.trash + "/item"],
            text(error)
        )
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try treeState(asideCopy, .copied), sourceCopied)
        XCTAssertEqual(try listedNames(atPath: f.source), [])
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try String(contentsOfFile: gonePath, encoding: .utf8), "u6c-source")
    }

    /// Twelfth Audit point 7 (U6d): foreign item created at `target/item` in `returnStarting` keeps all four places occupied and certain.
    func testVolumeUndoReplaceForeignAtDestinationDuringReturn() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let targetItem = f.target + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "returnStarting", hooked.claim() else { return }
            try put(targetItem, "u6d-foreign")
        }
        try put(f.source + "/item", "u6d-source")
        try put(targetItem, "u6d-orig")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(targetItem, .removal)

        try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        XCTAssertTrue(f.history.canUndo)
        let trashStart = f.trashLog.steps.count
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        guard let h2 = try hiddenFolderName(in: f.target) else { return }
        let asideCopy = f.target + "/" + h2 + "/copy"
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(
            failure,
            affected: [f.source + "/item", targetItem, f.trash + "/item", asideCopy],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(try String(contentsOfFile: f.trash + "/item", encoding: .utf8), "u6d-orig")
        XCTAssertEqual(try treeState(f.trash + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "u6d-foreign")
        XCTAssertEqual(try String(contentsOfFile: asideCopy, encoding: .utf8), "u6d-source")
        XCTAssertEqual(try treeState(asideCopy, .copied), sourceCopied)
        XCTAssertEqual(try String(contentsOfFile: f.source + "/item", encoding: .utf8), "u6d-source")
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
    }

    /// Twelfth Audit point 7 (U6er): Replace and successful Undo through leaf and intermediate symlinks.
    func testVolumeUndoReplaceThroughSymlinks() async throws {
        for isIntermediate in [false, true] {
            let label = "isIntermediate=\(isIntermediate)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.useIsolatedTrash = true
            let sourceDir: String
            let targetDir: String
            let sourceLink: String
            let targetLink: String
            if isIntermediate {
                XCTAssertEqual(mkdir(f.source + "/sub", 0o755), 0, label)
                XCTAssertEqual(mkdir(f.target + "/sub", 0o755), 0, label)
                sourceLink = f.root.path + "/sourceMid"
                targetLink = f.root.path + "/targetMid"
                XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
                XCTAssertEqual(symlink(f.target, targetLink), 0, label)
                sourceDir = sourceLink + "/sub"
                targetDir = targetLink + "/sub"
            } else {
                sourceLink = f.root.path + "/sourceLink"
                targetLink = f.root.path + "/targetLink"
                XCTAssertEqual(symlink(f.source, sourceLink), 0, label)
                XCTAssertEqual(symlink(f.target, targetLink), 0, label)
                sourceDir = sourceLink
                targetDir = targetLink
            }
            let realSourceDir = isIntermediate ? f.source + "/sub" : f.source
            let realTargetDir = isIntermediate ? f.target + "/sub" : f.target
            f.extraCrossSources = [sourceDir]
            f.extraCrossTargets = [targetDir]

            try put(realSourceDir + "/file", "via-link")
            try makeSmallTree(at: realSourceDir + "/folder")
            try put(realTargetDir + "/file", "orig-file")
            try makeSmallTree(at: realTargetDir + "/folder")
            let fileCopied = try treeState(realSourceDir + "/file", .copied)
            let folderCopied = try treeState(realSourceDir + "/folder", .copied)
            let origFileRemoval = try treeState(realTargetDir + "/file", .removal)
            let origFolderRemoval = try treeState(realTargetDir + "/folder", .removal)
            let sourceLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink)
            let targetLinkBefore = try FileManager.default.destinationOfSymbolicLink(atPath: targetLink)

            try await f.move([URL(exactPath: sourceDir + "/file"), URL(exactPath: sourceDir + "/folder")],
                             to: URL(exactPath: targetDir),
                             resolveConflict: { _, _ in CopyConflictDecision(choice: .replace, applyToRemaining: true) })
            XCTAssertTrue(f.history.canUndo, label)
            let trashStart = f.trashLog.steps.count
            XCTAssertEqual(trashStart, 2, label)

            let (error, progress, _) = try await f.runUndo()
            XCTAssertNil(error, "\(label): \(text(error))")
            XCTAssertNil(progress.attempted, label)
            XCTAssertEqual(progress.completed.map(plain), [
                plain(targetDir + "/folder"),
                plain(targetDir + "/file")
            ], label)
            XCTAssertEqual(f.trashLog.steps.count, trashStart, label)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
            XCTAssertEqual(try listedNames(atPath: realTargetDir).sorted(), ["file", "folder"], label)
            XCTAssertEqual(try listedNames(atPath: realSourceDir).sorted(), ["file", "folder"], label)
            XCTAssertEqual(try treeState(realSourceDir + "/file", .copied), fileCopied, label)
            XCTAssertEqual(try treeState(realSourceDir + "/folder", .copied), folderCopied, label)
            XCTAssertEqual(try treeState(realTargetDir + "/file", .removal), origFileRemoval, label)
            XCTAssertEqual(try treeState(realTargetDir + "/folder", .removal), origFolderRemoval, label)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sourceLink), sourceLinkBefore, label)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: targetLink), targetLinkBefore, label)
        }
    }

    /// Twelfth Audit point 7 (U6f) and point 8 (UN5): appending to `S` in `returnPlaced` refuses removing `H2/copy`
    /// in both `.atomic` and `.fat`, keeping `H2/copy` complete and marking only `trash/item` uncertain.
    func testVolumeUndoReplaceModifiedCopyInReturnPlacedRefusesRemovingAside() async throws {
        for mode in [CrossVolumeFixture.ExchangeMode.atomic, .fat] {
            let label = "mode=\(mode.rawValue)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.exchangeMode = mode
            f.useIsolatedTrash = true
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            let sourceItem = f.source + "/item"
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "returnPlaced", hooked.claim() else { return }
                try append("appended", to: sourceItem)
            }
            try put(sourceItem, "u6f-source")
            try put(f.target + "/item", "u6f-orig")
            let sourceCopied = try treeState(sourceItem, .copied)
            let occupiedRemoval = try treeState(f.target + "/item", .removal)
            let occupiedCopied = try treeState(f.target + "/item", .copied)

            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            XCTAssertTrue(f.history.canUndo, label)
            let trashStart = f.trashLog.steps.count
            let removeStart = f.removeLog.steps.count

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, label)
            XCTAssertEqual(f.removeLog.steps.count, removeStart, label)
            XCTAssertEqual(f.trashLog.steps.count, trashStart, label)
            guard let h2 = try hiddenFolderName(in: f.target, label) else { return }
            let asideCopy = f.target + "/" + h2 + "/copy"
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(label): \(text(error))")
            assertPlaces(
                failure,
                affected: [sourceItem, f.target + "/item", f.trash + "/item", asideCopy],
                uncertain: [f.trash + "/item"],
                "\(label): \(text(error))"
            )
            XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")), label)
            XCTAssertEqual(progress.completed, [], label)
            XCTAssertEqual(try treeState(asideCopy, .copied), sourceCopied, label)
            XCTAssertEqual(try String(contentsOfFile: sourceItem, encoding: .utf8), "u6f-sourceappended", label)
            if mode == .fat {
                XCTAssertEqual(try treeState(f.target + "/item", .copied), occupiedCopied, label)
            } else {
                XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval, label)
            }
            XCTAssertEqual(try listedNames(atPath: f.trash), [], label)
        }
    }

    /// Twelfth Audit point 7 (E1r): modifying `D` in `afterVolumeUndoFinishing` during Replace Undo removes nothing
    /// and reports `{source/item, target/item, trash/item}` with none uncertain.
    func testVolumeUndoReplaceDestinationChangedAfterFinishing() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        let targetItem = f.target + "/item"
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "afterVolumeUndoFinishing", hooked.claim() else { return }
            try append("new-user-data", to: targetItem)
        }
        try put(f.source + "/item", "e1r-source")
        try put(targetItem, "e1r-orig")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(targetItem, .removal)

        try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        XCTAssertTrue(f.history.canUndo)
        let trashStart = f.trashLog.steps.count
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(
            failure,
            affected: [f.source + "/item", targetItem, f.trash + "/item"],
            uncertain: [],
            text(error)
        )
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(try listedNames(atPath: f.target), ["item"])
        XCTAssertEqual(try String(contentsOfFile: f.source + "/item", encoding: .utf8), "e1r-source")
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "e1r-sourcenew-user-data")
        XCTAssertEqual(try String(contentsOfFile: f.trash + "/item", encoding: .utf8), "e1r-orig")
        XCTAssertEqual(try treeState(f.trash + "/item", .removal), occupiedRemoval)
    }

    /// Twelfth Audit point 7 (E2): modifying `D` or `O` in `afterVolumeUndoFinishing` during Replace Undo removes nothing
    /// and reports `{source/item, target/item, trash/item}` with none uncertain.
    func testVolumeUndoReplaceDestinationOrOriginalChangedAfterFinishing() async throws {
        for modifiesOriginal in [false, true] {
            let label = "modifiesOriginal=\(modifiesOriginal)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.useIsolatedTrash = true
            let inUndo = LockedBox<Bool>()
            inUndo.set(false)
            let hooked = OnceFlag()
            let targetItem = f.target + "/item"
            let trashItem = f.trash + "/item"
            let changedPath = modifiesOriginal ? trashItem : targetItem
            f.fault = { event, _, _ in
                guard inUndo.value == true, event == "afterVolumeUndoFinishing", hooked.claim() else { return }
                try append("changed", to: changedPath)
            }
            try put(f.source + "/item", "e2-source")
            try put(targetItem, "e2-orig")
            let sourceCopied = try treeState(f.source + "/item", .copied)
            let occupiedRemoval = try treeState(targetItem, .removal)

            try await f.move([f.url("source/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
            XCTAssertTrue(f.history.canUndo, label)
            let trashStart = f.trashLog.steps.count
            let removeStart = f.removeLog.steps.count

            inUndo.set(true)
            let (error, progress, _) = try await f.runUndo()
            XCTAssertTrue(hooked.isClaimed, label)
            XCTAssertEqual(f.removeLog.steps.count, removeStart, label)
            XCTAssertEqual(f.trashLog.steps.count, trashStart, label)
            let failure = error as? LocalCopyExecutionFailure
            XCTAssertEqual(failure?.disposition, .rollbackFailed, "\(label): \(text(error))")
            assertPlaces(
                failure,
                affected: [f.source + "/item", targetItem, trashItem],
                uncertain: [],
                "\(label): \(text(error))"
            )
            XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")), label)
            XCTAssertEqual(progress.completed, [], label)
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], label)
            XCTAssertEqual(try String(contentsOfFile: f.source + "/item", encoding: .utf8), "e2-source", label)
            XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied, label)
            if modifiesOriginal {
                XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "e2-source", label)
                XCTAssertEqual(try String(contentsOfFile: trashItem, encoding: .utf8), "e2-origchanged", label)
            } else {
                XCTAssertEqual(try String(contentsOfFile: targetItem, encoding: .utf8), "e2-sourcechanged", label)
                XCTAssertEqual(try String(contentsOfFile: trashItem, encoding: .utf8), "e2-orig", label)
                XCTAssertEqual(try treeState(trashItem, .removal), occupiedRemoval, label)
            }
        }
    }

    /// Twelfth Audit point 7 (C3) and point 8 (UN10): switching `sourceLink` in `returnPlaced` refuses removing `H2/copy`,
    /// reports `S` by its real path and all four places with only `trash/item` uncertain, and leaves `otherSource` unchanged.
    func testVolumeUndoReplaceSwitchedSourceLinkInReturnPlaced() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        f.useIsolatedTrash = true
        let sourceLink = f.root.path + "/sourceLink"
        let otherSource = f.root.path + "/otherSource"
        XCTAssertEqual(mkdir(otherSource, 0o755), 0)
        try put(otherSource + "/foreign", "untouched")
        XCTAssertEqual(symlink(f.source, sourceLink), 0)
        f.extraCrossSources = [sourceLink]

        let inUndo = LockedBox<Bool>()
        inUndo.set(false)
        let hooked = OnceFlag()
        f.fault = { event, _, _ in
            guard inUndo.value == true, event == "returnPlaced", hooked.claim() else { return }
            XCTAssertEqual(unlink(sourceLink), 0)
            XCTAssertEqual(symlink(otherSource, sourceLink), 0)
        }
        try put(f.source + "/item", "c3-source")
        try put(f.target + "/item", "c3-orig")
        let sourceCopied = try treeState(f.source + "/item", .copied)
        let occupiedRemoval = try treeState(f.target + "/item", .removal)
        let otherBefore = try treeState(otherSource)

        try await f.move([URL(exactPath: sourceLink + "/item")], resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        XCTAssertTrue(f.history.canUndo)
        let trashStart = f.trashLog.steps.count
        let removeStart = f.removeLog.steps.count

        inUndo.set(true)
        let (error, progress, _) = try await f.runUndo()
        XCTAssertTrue(hooked.isClaimed)
        XCTAssertEqual(f.removeLog.steps.count, removeStart)
        XCTAssertEqual(f.trashLog.steps.count, trashStart)
        guard let h2 = try hiddenFolderName(in: f.target) else { return }
        let asideCopy = f.target + "/" + h2 + "/copy"
        let failure = error as? LocalCopyExecutionFailure
        XCTAssertEqual(failure?.disposition, .rollbackFailed, text(error))
        assertPlaces(
            failure,
            affected: [f.source + "/item", f.target + "/item", f.trash + "/item", asideCopy],
            uncertain: [f.trash + "/item"],
            text(error)
        )
        XCTAssertEqual(progress.attempted.map(plain), plain(f.url("target/item")))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(try treeState(asideCopy, .copied), sourceCopied)
        XCTAssertEqual(try treeState(f.source + "/item", .copied), sourceCopied)
        XCTAssertEqual(try treeState(f.target + "/item", .removal), occupiedRemoval)
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try treeState(otherSource), otherBefore)
    }

    // MARK: G3a — Last point of cancellation

    private enum TaskOutcome: Sendable {
        case finished
        case failed(Error)

        var error: Error? {
            if case .failed(let error) = self { return error }
            return nil
        }
    }

    func testLocalTransferControlFinishingAndPauseRaces() async throws {
        // (a) Cancel first: cancel() == true, beginFinishing throws CancellationError, isFinishing == false, onFinishing never ran.
        do {
            let events = StepLog()
            let control = LocalTransferControl(
                supportsPause: true,
                onPaused: { events.add("paused", "") },
                onFinishing: { events.add("finishing", "") }
            )
            XCTAssertTrue(control.cancel(), "a: cancel before finishing")
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "a done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "a: task did not finish")
            XCTAssertTrue(result.error is CancellationError, "a: \(text(result.error))")
            XCTAssertFalse(control.isFinishing, "a: isFinishing")
            XCTAssertEqual(events.steps, [], "a: callbacks")
        }

        // (b) After finishing: cancel() == false, pause() leaves .running, isFinishing == true,
        //     onFinishing ran once and could use the control without a deadlock.
        do {
            let events = StepLog()
            let controlBox = LockedBox<LocalTransferControl>()
            let inCallback = LockedBox<(cancel: Bool?, isFinishing: Bool?)>()
            let control = LocalTransferControl(
                supportsPause: true,
                onPaused: { events.add("paused", "") },
                onFinishing: {
                    events.add("finishing", "")
                    let cancelResult = controlBox.value?.cancel()
                    let finishingFlag = controlBox.value?.isFinishing
                    inCallback.set((cancelResult, finishingFlag))
                }
            )
            controlBox.set(control)
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "b done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "b: task did not finish")
            XCTAssertNil(result.error, "b: \(text(result.error))")
            XCTAssertTrue(control.isFinishing, "b: isFinishing")
            XCTAssertEqual(events.steps, ["finishing"], "b: onFinishing count")
            XCTAssertEqual(inCallback.value?.cancel, false, "b: cancel inside onFinishing")
            XCTAssertEqual(inCallback.value?.isFinishing, true, "b: isFinishing inside onFinishing")
            XCTAssertFalse(control.cancel(), "b: cancel after finishing")
            control.pause()
            XCTAssertEqual(control.phase, .running, "b: pause after finishing")
            XCTAssertTrue(control.isFinishing, "b: still finishing")
        }

        // (c) Pause first: onPaused runs while isFinishing == false and onFinishing has not run; after resume() it finishes.
        do {
            let events = StepLog()
            let controlBox = LockedBox<LocalTransferControl>()
            let finishingAtPause = LockedBox<Bool>()
            let eventsAtPause = LockedBox<[String]>()
            let paused = expectation(description: "c paused")
            let control = LocalTransferControl(
                supportsPause: true,
                onPaused: {
                    finishingAtPause.set(controlBox.value?.isFinishing ?? true)
                    eventsAtPause.set(events.steps)
                    events.add("paused", "")
                    paused.fulfill()
                },
                onFinishing: { events.add("finishing", "") }
            )
            controlBox.set(control)
            control.pause()
            XCTAssertEqual(control.phase, .pausing, "c: pausing")
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "c done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [paused], timeout: 10)
            XCTAssertEqual(control.phase, .paused, "c: paused")
            XCTAssertEqual(finishingAtPause.value, false, "c: isFinishing in onPaused")
            XCTAssertEqual(eventsAtPause.value, [], "c: onFinishing before onPaused")
            XCTAssertFalse(control.isFinishing, "c: isFinishing while paused")
            XCTAssertEqual(events.steps, ["paused"], "c: events while paused")
            control.resume()
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "c: task did not finish")
            XCTAssertNil(result.error, "c: \(text(result.error))")
            XCTAssertTrue(control.isFinishing, "c: isFinishing after resume")
            XCTAssertEqual(control.phase, .running, "c: phase after resume")
            XCTAssertEqual(events.steps, ["paused", "finishing"], "c: final events")
        }

        // (d) Pause first and cancel() while it waits: cancel() == true, CancellationError, isFinishing == false.
        do {
            let events = StepLog()
            let paused = expectation(description: "d paused")
            let control = LocalTransferControl(
                supportsPause: true,
                onPaused: {
                    events.add("paused", "")
                    paused.fulfill()
                },
                onFinishing: { events.add("finishing", "") }
            )
            control.pause()
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "d done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [paused], timeout: 10)
            XCTAssertEqual(control.phase, .paused, "d: paused")
            XCTAssertFalse(control.isFinishing, "d: isFinishing while paused")
            XCTAssertTrue(control.cancel(), "d: cancel while paused")
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "d: task did not finish")
            XCTAssertTrue(result.error is CancellationError, "d: \(text(result.error))")
            XCTAssertFalse(control.isFinishing, "d: isFinishing after cancel")
            XCTAssertEqual(events.steps, ["paused"], "d: final events")
        }

        // (e) supportsPause: false: pause() leaves .running; ALWAYS call resume() before anything that can wait;
        //     beginFinishing() succeeds and onPaused never ran.
        do {
            let events = StepLog()
            let control = LocalTransferControl(
                supportsPause: false,
                onPaused: { events.add("paused", "") },
                onFinishing: { events.add("finishing", "") }
            )
            XCTAssertFalse(control.supportsPause, "e: supportsPause")
            control.pause()
            XCTAssertEqual(control.phase, .running, "e: pause ignored without pause support")
            control.resume()
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "e done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "e: task did not finish")
            XCTAssertNil(result.error, "e: \(text(result.error))")
            XCTAssertTrue(control.isFinishing, "e: isFinishing")
            XCTAssertEqual(events.steps, ["finishing"], "e: onPaused must not run")
            XCTAssertFalse(control.cancel(), "e: cancel after finishing")
        }

        // (f) Direct Task.cancel before beginFinishing() (release task only after cancellation): CancellationError, isFinishing == false.
        do {
            let events = StepLog()
            let control = LocalTransferControl(
                supportsPause: true,
                onPaused: { events.add("paused", "") },
                onFinishing: { events.add("finishing", "") }
            )
            let started = expectation(description: "f started")
            let gate = DispatchSemaphore(value: 0)
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "f done")
            let task = Task.detached {
                defer { done.fulfill() }
                started.fulfill()
                guard gate.wait(timeout: .now() + 10) == .success else {
                    outcome.set(.failed(Injected()))
                    return
                }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { gate.signal(); control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [started], timeout: 10)
            task.cancel()
            gate.signal()
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "f: task did not finish")
            XCTAssertTrue(result.error is CancellationError, "f: \(text(result.error))")
            XCTAssertFalse(control.isFinishing, "f: isFinishing")
            XCTAssertEqual(events.steps, [], "f: callbacks")
        }

        // (g) Without a control: normal task succeeds, cancelled task throws CancellationError.
        do {
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "g normal done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(nil) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { task.cancel() }
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "g normal: task did not finish")
            XCTAssertNil(result.error, "g normal: \(text(result.error))")
        }
        do {
            let started = expectation(description: "g cancelled started")
            let gate = DispatchSemaphore(value: 0)
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "g cancelled done")
            let task = Task.detached {
                defer { done.fulfill() }
                started.fulfill()
                guard gate.wait(timeout: .now() + 10) == .success else {
                    outcome.set(.failed(Injected()))
                    return
                }
                do {
                    try LocalTransferControl.$current.withValue(nil) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { gate.signal(); task.cancel() }
            await fulfillment(of: [started], timeout: 10)
            task.cancel()
            gate.signal()
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "g cancelled: task did not finish")
            XCTAssertTrue(result.error is CancellationError, "g cancelled: \(text(result.error))")
        }

        // (h) LocalTransferControl { ... } trailing closure runs as onPaused and not when finishing starts.
        do {
            let events = StepLog()
            let control = LocalTransferControl { events.add("trailing", "") }
            XCTAssertTrue(control.supportsPause, "h1: supportsPause")
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "h1 done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "h1: task did not finish")
            XCTAssertNil(result.error, "h1: \(text(result.error))")
            XCTAssertTrue(control.isFinishing, "h1: isFinishing")
            XCTAssertEqual(events.steps, [], "h1: trailing closure must not run on finishing")
        }
        do {
            let events = StepLog()
            let paused = expectation(description: "h2 paused")
            let control = LocalTransferControl {
                events.add("trailing", "")
                paused.fulfill()
            }
            control.pause()
            let outcome = LockedBox<TaskOutcome>()
            let done = expectation(description: "h2 done")
            let task = Task.detached {
                defer { done.fulfill() }
                do {
                    try LocalTransferControl.$current.withValue(control) {
                        try LocalTransferControl.beginFinishing()
                    }
                    outcome.set(.finished)
                } catch {
                    outcome.set(.failed(error))
                }
            }
            defer { control.resume(); control.cancel(); task.cancel() }
            await fulfillment(of: [paused], timeout: 10)
            XCTAssertEqual(events.steps, ["trailing"], "h2: trailing closure runs on pause")
            XCTAssertFalse(control.isFinishing, "h2: not finishing while paused")
            control.resume()
            await fulfillment(of: [done], timeout: 10)
            let result = try XCTUnwrap(outcome.value, "h2: task did not finish")
            XCTAssertNil(result.error, "h2: \(text(result.error))")
            XCTAssertTrue(control.isFinishing, "h2: isFinishing")
            XCTAssertEqual(events.steps, ["trailing"], "h2: trailing closure not called again on finishing")
        }
    }

    func testVolumeMoveFinishingGate() async throws {
        let noConflict: CopyConflictResolver = { _, _ in
            XCTFail("Unexpected conflict")
            return CopyConflictDecision(choice: .skip)
        }

        for supportsPause in [true, false] {
            let mode = "supportsPause=\(supportsPause)"

            // (a) cancel() in beforeFinishing returns true, throws CancellationError, root unchanged, onFinishing never ran.
            do {
                let desc = "a \(mode)"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.source + "/item", "content-a-\(supportsPause)")
                let beforeRoot = try treeState(f.root.path, .removal)
                let events = StepLog()
                let cancelResult = LockedBox<Bool>()
                let hooked = OnceFlag()
                let control = LocalTransferControl(
                    supportsPause: supportsPause,
                    onPaused: { events.add("paused", "") },
                    onFinishing: { events.add("finishing", "") }
                )
                f.fault = { event, _, _ in
                    guard event == "beforeFinishing", hooked.claim() else { return }
                    cancelResult.set(control.cancel())
                }
                let outcome = LockedBox<TaskOutcome>()
                let done = expectation(description: desc)
                let task = Task {
                    defer { done.fulfill() }
                    do {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move([f.url("source/item")], resolveConflict: noConflict)
                        }
                        outcome.set(.finished)
                    } catch {
                        outcome.set(.failed(error))
                    }
                }
                defer { control.resume(); control.cancel(); task.cancel() }
                await fulfillment(of: [done], timeout: 10)
                let result = try XCTUnwrap(outcome.value, desc)
                XCTAssertTrue(hooked.isClaimed, desc)
                XCTAssertEqual(cancelResult.value, true, desc)
                XCTAssertTrue(result.error is CancellationError, "\(desc): \(text(result.error))")
                XCTAssertFalse(control.isFinishing, desc)
                XCTAssertEqual(events.steps, [], desc)
                XCTAssertEqual(try treeState(f.root.path, .removal), beforeRoot, desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.target), [], desc)
                XCTAssertFalse(f.history.canUndo, desc)
                XCTAssertEqual(f.trashLog.steps, [], desc)
                XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
            }

            // (b) cancel() in afterFinishing returns false, onFinishing ran once before hook, move succeeds with .moved.
            do {
                let desc = "b \(mode)"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.source + "/item", "content-b-\(supportsPause)")
                let expectedItem = try treeState(f.source + "/item", .copied)
                let events = StepLog()
                let beforeHookEvents = LockedBox<[String]>()
                let cancelResult = LockedBox<Bool>()
                let hooked = OnceFlag()
                let control = LocalTransferControl(
                    supportsPause: supportsPause,
                    onPaused: { events.add("paused", "") },
                    onFinishing: { events.add("finishing", "") }
                )
                f.fault = { event, _, _ in
                    guard event == "afterFinishing", hooked.claim() else { return }
                    beforeHookEvents.set(events.steps)
                    events.add("afterFinishing", "")
                    cancelResult.set(control.cancel())
                }
                let outcome = LockedBox<TaskOutcome>()
                let done = expectation(description: desc)
                let task = Task {
                    defer { done.fulfill() }
                    do {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move([f.url("source/item")], resolveConflict: noConflict)
                        }
                        outcome.set(.finished)
                    } catch {
                        outcome.set(.failed(error))
                    }
                }
                defer { control.resume(); control.cancel(); task.cancel() }
                await fulfillment(of: [done], timeout: 10)
                let result = try XCTUnwrap(outcome.value, desc)
                XCTAssertTrue(hooked.isClaimed, desc)
                XCTAssertEqual(beforeHookEvents.value, ["finishing"], desc)
                XCTAssertEqual(events.steps, ["finishing", "afterFinishing"], desc)
                XCTAssertEqual(cancelResult.value, false, desc)
                XCTAssertNil(result.error, "\(desc): \(text(result.error))")
                XCTAssertTrue(control.isFinishing, desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.target + "/item", .copied), expectedItem, desc)
                XCTAssertTrue(f.history.canUndo, desc)
                XCTAssertEqual(f.results.map(\.outcome), [.moved], desc)
                XCTAssertEqual(f.trashLog.steps, [], desc)
                XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
            }

            // (c) Direct task cancel in afterFinishing and separately in the first calls.remove: move still completes.
            for point in ["afterFinishing", "remove"] {
                let desc = "c \(point) \(mode)"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.source + "/item", "content-c-\(point)-\(supportsPause)")
                let expectedItem = try treeState(f.source + "/item", .copied)
                let events = StepLog()
                let hooked = OnceFlag()
                let control = LocalTransferControl(
                    supportsPause: supportsPause,
                    onPaused: { events.add("paused", "") },
                    onFinishing: { events.add("finishing", "") }
                )
                if point == "afterFinishing" {
                    f.fault = { event, _, _ in
                        guard event == "afterFinishing", hooked.claim() else { return }
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                } else {
                    f.removeHook = { step, _, _, _ in
                        if step == 1, hooked.claim() { withUnsafeCurrentTask { $0?.cancel() } }
                        return nil
                    }
                }
                let outcome = LockedBox<TaskOutcome>()
                let done = expectation(description: desc)
                let task = Task {
                    defer { done.fulfill() }
                    do {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move([f.url("source/item")], resolveConflict: noConflict)
                        }
                        outcome.set(.finished)
                    } catch {
                        outcome.set(.failed(error))
                    }
                }
                defer { control.resume(); control.cancel(); task.cancel() }
                await fulfillment(of: [done], timeout: 10)
                let result = try XCTUnwrap(outcome.value, desc)
                XCTAssertTrue(hooked.isClaimed, desc)
                XCTAssertNil(result.error, "\(desc): \(text(result.error))")
                XCTAssertTrue(control.isFinishing, desc)
                XCTAssertEqual(events.steps, ["finishing"], desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.target + "/item", .copied), expectedItem, desc)
                XCTAssertTrue(f.history.canUndo, desc)
                XCTAssertEqual(f.results.map(\.outcome), [.moved], desc)
                XCTAssertEqual(f.trashLog.steps, [], desc)
                XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
            }

            if supportsPause {
                // (d) Only with pause support: pause() in beforeFinishing -> onPaused runs, both exist, isFinishing == false.
                //     With resume() it completes; with control.cancel() (returns true) it rolls back completely.
                for resumes in [true, false] {
                    let desc = "d resumes=\(resumes)"
                    let f = try CrossVolumeFixture(in: fixtureRoot())
                    try put(f.source + "/item", "content-d-\(resumes)")
                    let beforeRoot = try treeState(f.root.path, .removal)
                    let expectedItem = try treeState(f.source + "/item", .copied)
                    let events = StepLog()
                    let hooked = OnceFlag()
                    let paused = expectation(description: "\(desc) paused")
                    let control = LocalTransferControl(
                        supportsPause: true,
                        onPaused: {
                            events.add("paused", "")
                            paused.fulfill()
                        },
                        onFinishing: { events.add("finishing", "") }
                    )
                    f.fault = { event, _, _ in
                        guard event == "beforeFinishing", hooked.claim() else { return }
                        control.pause()
                    }
                    let outcome = LockedBox<TaskOutcome>()
                    let done = expectation(description: "\(desc) done")
                    let task = Task {
                        defer { done.fulfill() }
                        do {
                            try await LocalTransferControl.$current.withValue(control) {
                                try await f.move([f.url("source/item")], resolveConflict: noConflict)
                            }
                            outcome.set(.finished)
                        } catch {
                            outcome.set(.failed(error))
                        }
                    }
                    defer { control.resume(); control.cancel(); task.cancel() }
                    await fulfillment(of: [paused], timeout: 10)
                    XCTAssertTrue(hooked.isClaimed, desc)
                    XCTAssertEqual(control.phase, .paused, desc)
                    XCTAssertFalse(control.isFinishing, desc)
                    XCTAssertEqual(events.steps, ["paused"], desc)
                    XCTAssertEqual(try listedNames(atPath: f.source), ["item"], desc)
                    XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                    XCTAssertEqual(try treeState(f.target + "/item", .copied), expectedItem, desc)
                    if resumes {
                        control.resume()
                        await fulfillment(of: [done], timeout: 10)
                        let result = try XCTUnwrap(outcome.value, desc)
                        XCTAssertNil(result.error, "\(desc): \(text(result.error))")
                        XCTAssertTrue(control.isFinishing, desc)
                        XCTAssertEqual(events.steps, ["paused", "finishing"], desc)
                        XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                        XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                        XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                        XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                        XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                        XCTAssertEqual(try treeState(f.target + "/item", .copied), expectedItem, desc)
                        XCTAssertTrue(f.history.canUndo, desc)
                        XCTAssertEqual(f.results.map(\.outcome), [.moved], desc)
                        XCTAssertEqual(f.trashLog.steps, [], desc)
                        XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
                    } else {
                        XCTAssertTrue(control.cancel(), desc)
                        await fulfillment(of: [done], timeout: 10)
                        let result = try XCTUnwrap(outcome.value, desc)
                        XCTAssertTrue(result.error is CancellationError, "\(desc): \(text(result.error))")
                        XCTAssertFalse(control.isFinishing, desc)
                        XCTAssertEqual(events.steps, ["paused"], desc)
                        XCTAssertEqual(try treeState(f.root.path, .removal), beforeRoot, desc)
                        XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                        XCTAssertEqual(try listedNames(atPath: f.target), [], desc)
                        XCTAssertFalse(f.history.canUndo, desc)
                        XCTAssertEqual(f.trashLog.steps, [], desc)
                        XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
                    }
                }
            } else {
                // (e) Only without pause support: pause() in beforeFinishing does not stop it, phase stays .running,
                //     onPaused never ran, and it completes.
                let desc = "e supportsPause=false"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.source + "/item", "content-e")
                let expectedItem = try treeState(f.source + "/item", .copied)
                let events = StepLog()
                let hooked = OnceFlag()
                let phaseAfterPause = LockedBox<LocalTransferControl.Phase>()
                let control = LocalTransferControl(
                    supportsPause: false,
                    onPaused: { events.add("paused", "") },
                    onFinishing: { events.add("finishing", "") }
                )
                f.fault = { event, _, _ in
                    guard event == "beforeFinishing", hooked.claim() else { return }
                    control.pause()
                    phaseAfterPause.set(control.phase)
                }
                let outcome = LockedBox<TaskOutcome>()
                let done = expectation(description: desc)
                let task = Task {
                    defer { done.fulfill() }
                    do {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move([f.url("source/item")], resolveConflict: noConflict)
                        }
                        outcome.set(.finished)
                    } catch {
                        outcome.set(.failed(error))
                    }
                }
                defer { control.resume(); control.cancel(); task.cancel() }
                await fulfillment(of: [done], timeout: 10)
                let result = try XCTUnwrap(outcome.value, desc)
                XCTAssertTrue(hooked.isClaimed, desc)
                XCTAssertEqual(phaseAfterPause.value, .running, desc)
                XCTAssertEqual(control.phase, .running, desc)
                XCTAssertNil(result.error, "\(desc): \(text(result.error))")
                XCTAssertTrue(control.isFinishing, desc)
                XCTAssertEqual(events.steps, ["finishing"], desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.target + "/item", .copied), expectedItem, desc)
                XCTAssertTrue(f.history.canUndo, desc)
                XCTAssertEqual(f.results.map(\.outcome), [.moved], desc)
                XCTAssertEqual(f.trashLog.steps, [], desc)
                XCTAssertEqual(f.removeLog.steps, ["item 0"], desc)
            }

            // (f) Same-volume batch (same/item -> target/): never starts finishing, isFinishing == false, onFinishing never ran.
            do {
                let desc = "f same-volume \(mode)"
                let f = try CrossVolumeFixture(in: fixtureRoot())
                try put(f.same + "/item", "content-f-\(supportsPause)")
                let expectedItem = try treeState(f.same + "/item", .removal)
                let events = StepLog()
                let control = LocalTransferControl(
                    supportsPause: supportsPause,
                    onPaused: { events.add("paused", "") },
                    onFinishing: { events.add("finishing", "") }
                )
                let outcome = LockedBox<TaskOutcome>()
                let done = expectation(description: desc)
                let task = Task {
                    defer { done.fulfill() }
                    do {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move([f.url("same/item")], resolveConflict: noConflict)
                        }
                        outcome.set(.finished)
                    } catch {
                        outcome.set(.failed(error))
                    }
                }
                defer { control.resume(); control.cancel(); task.cancel() }
                await fulfillment(of: [done], timeout: 10)
                let result = try XCTUnwrap(outcome.value, desc)
                XCTAssertNil(result.error, "\(desc): \(text(result.error))")
                XCTAssertFalse(control.isFinishing, desc)
                XCTAssertEqual(events.steps, [], desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.target + "/item", .removal), expectedItem, desc)
                XCTAssertTrue(f.history.canUndo, desc)
                XCTAssertEqual(f.results.map(\.outcome), [.moved], desc)
                XCTAssertEqual(f.trashLog.steps, [], desc)
                XCTAssertEqual(f.removeLog.steps, [], desc)
            }
        }
    }

    func testVolumeMoveCancelInsideLargeFileWithoutPauseSupport() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let file = f.source + "/large"
        let size = 32 * 1024 * 1024
        let chunk = Data(repeating: 0x5A, count: 1024 * 1024)
        let fd = open(file, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        for _ in 0..<32 { chunk.withUnsafeBytes { _ = write(fd, $0.baseAddress, chunk.count) } }
        close(fd)
        let beforeSource = try treeState(f.source, .contents)
        let events = StepLog()
        let control = LocalTransferControl(
            supportsPause: false,
            onPaused: { events.add("paused", "") },
            onFinishing: { events.add("finishing", "") }
        )
        let cancelled = OnceFlag()
        let cancelResult = LockedBox<Bool>()
        let startedAt = LockedBox<Date>()
        let copiedSize = LockedBox<Int64>()
        let targetFile = f.target + "/large"
        let outcome = LockedBox<TaskOutcome>()
        let done = expectation(description: "cancel inside 32 MB file without pause support")
        let task = Task {
            defer { done.fulfill() }
            do {
                try await LocalTransferControl.$current.withValue(control) {
                    try await f.move([f.url("source/large")]) { report in
                        guard let bytes = report.completedBytes, bytes > 0, bytes < Int64(size), cancelled.claim() else { return }
                        copiedSize.set((try? status(targetFile))?.st_size ?? bytes)
                        startedAt.set(Date())
                        cancelResult.set(control.cancel())
                    }
                }
                outcome.set(.finished)
            } catch {
                outcome.set(.failed(error))
            }
        }
        defer { control.resume(); control.cancel(); task.cancel() }
        await fulfillment(of: [done], timeout: 10)
        let elapsed = startedAt.value.map { Date().timeIntervalSince($0) } ?? 99
        print("VOLUMEMOVE G3a cancel inside 32 MB file: \(String(format: "%.3f", elapsed)) s, copy size \(copiedSize.value ?? -1)")
        let result = try XCTUnwrap(outcome.value, "task did not finish")
        XCTAssertTrue(cancelled.isClaimed, "Cancellation must trigger inside the file")
        XCTAssertEqual(cancelResult.value, true)
        XCTAssertTrue(result.error is CancellationError, text(result.error))
        XCTAssertLessThan(elapsed, 2.0)
        XCTAssertLessThan(copiedSize.value ?? Int64(size), Int64(size))
        XCTAssertFalse(control.isFinishing)
        XCTAssertEqual(events.steps, [])
        XCTAssertFalse(f.history.canUndo)
        XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"])
        XCTAssertEqual(try listedNames(atPath: f.same), [])
        XCTAssertEqual(try listedNames(atPath: f.target), [])
        XCTAssertEqual(try listedNames(atPath: f.trash), [])
        XCTAssertEqual(try treeState(f.source, .contents), beforeSource)
        XCTAssertEqual(f.trashLog.steps, [])
        XCTAssertEqual(f.removeLog.steps, [])
    }

    func testVolumeMoveBatchByteProgress() async throws {
        let mb: Int64 = 1_048_576
        let noConflict: CopyConflictResolver = { _, _ in
            XCTFail("Unexpected conflict")
            return CopyConflictDecision(choice: .skip)
        }

        // (a) source/a 2 MB, source/b 3 MB
        do {
            let desc = "T4(a)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 2, byte: 0x41)
            try Self.writeRealBytes(f.source + "/b", megabytes: 3, byte: 0x42)
            let beforeA = try treeState(f.source + "/a", .copied)
            let beforeB = try treeState(f.source + "/b", .copied)
            let reports = ReportLog()
            let beforeCopyB = LockedBox<FileOperationProgress>()
            let removeCalls = StepLog()
            let removeReports = ReportLog()
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", source.lastPathComponent == "b", let last = reports.values.last {
                    beforeCopyB.set(last)
                } else if event == "beforeRemoveSource" {
                    removeCalls.add(source.lastPathComponent, "")
                    if let last = reports.values.last { removeReports.add(last) }
                }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: noConflict) { reports.add($0) }
            let all = reports.values
            XCTAssertFalse(all.isEmpty, desc)
            assertProgressProperties(all, desc)
            XCTAssertEqual(beforeCopyB.value, expectedMoveReport(0, 2, bytes: 2 * mb, totalBytes: 5 * mb), desc)
            XCTAssertEqual(removeCalls.steps, ["a", "b"], desc)
            let expectedRemove = [
                expectedMoveReport(0, 2, bytes: 5 * mb, totalBytes: 5 * mb),
                expectedMoveReport(1, 2, bytes: 5 * mb, totalBytes: 5 * mb)
            ]
            XCTAssertEqual(removeReports.values, expectedRemove, desc)
            XCTAssertEqual(removeReports.values.compactMap(mutationFraction), [0.999, 0.999], desc)
            XCTAssertEqual(all.last, expectedMoveReport(2, 2, bytes: 5 * mb, totalBytes: 5 * mb), desc)
            XCTAssertEqual(all.last.flatMap(mutationFraction), 1.0, desc)
            XCTAssertTrue(all.allSatisfy { $0.totalBytes == 5 * mb }, "\(desc): not all totals were 5 MB")
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), beforeB, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (b) same/x 1 MB, source/a 2 MB, same/y 4 MB, source/b 3 MB
        do {
            let desc = "T4(b)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.same + "/x", megabytes: 1, byte: 0x58)
            try Self.writeRealBytes(f.source + "/a", megabytes: 2, byte: 0x41)
            try Self.writeRealBytes(f.same + "/y", megabytes: 4, byte: 0x59)
            try Self.writeRealBytes(f.source + "/b", megabytes: 3, byte: 0x42)
            let beforeX = try treeState(f.same + "/x", .removal)
            let beforeA = try treeState(f.source + "/a", .copied)
            let beforeY = try treeState(f.same + "/y", .removal)
            let beforeB = try treeState(f.source + "/b", .copied)
            let reports = ReportLog()
            let beforeCopyA = LockedBox<FileOperationProgress>()
            let beforeCopyB = LockedBox<FileOperationProgress>()
            let removeCalls = StepLog()
            let removeReports = ReportLog()
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", let last = reports.values.last {
                    if source.lastPathComponent == "a" { beforeCopyA.set(last) }
                    if source.lastPathComponent == "b" { beforeCopyB.set(last) }
                } else if event == "beforeRemoveSource" {
                    removeCalls.add(source.lastPathComponent, "")
                    if let last = reports.values.last { removeReports.add(last) }
                }
            }
            try await f.move(
                [f.url("same/x"), f.url("source/a"), f.url("same/y"), f.url("source/b")],
                resolveConflict: noConflict
            ) { reports.add($0) }
            let all = reports.values
            XCTAssertFalse(all.isEmpty, desc)
            assertProgressProperties(all, desc)
            XCTAssertEqual(beforeCopyA.value, expectedMoveReport(1, 4), desc)
            XCTAssertEqual(beforeCopyB.value, expectedMoveReport(2, 4, bytes: 2 * mb, totalBytes: 5 * mb), desc)
            XCTAssertEqual(all.first(where: { $0.totalBytes != nil })?.totalBytes, 9 * mb, desc)
            XCTAssertEqual(removeCalls.steps, ["a", "b"], desc)
            XCTAssertEqual(removeReports.values, [
                expectedMoveReport(2, 4, bytes: 5 * mb, totalBytes: 5 * mb),
                expectedMoveReport(3, 4, bytes: 5 * mb, totalBytes: 5 * mb)
            ], desc)
            XCTAssertEqual(all.last, expectedMoveReport(4, 4, bytes: 5 * mb, totalBytes: 5 * mb), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b", "x", "y"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/x", .removal), beforeX, desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.target + "/y", .removal), beforeY, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), beforeB, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (c) same/x, same/y
        do {
            let desc = "T4(c)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/x", "same-x")
            try put(f.same + "/y", "same-y")
            let beforeX = try treeState(f.same + "/x", .removal)
            let beforeY = try treeState(f.same + "/y", .removal)
            let reports = ReportLog()
            try await f.move([f.url("same/x"), f.url("same/y")], resolveConflict: noConflict) { reports.add($0) }
            XCTAssertEqual(reports.values, [expectedMoveReport(1, 2), expectedMoveReport(2, 2)], desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["x", "y"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/x", .removal), beforeX, desc)
            XCTAssertEqual(try treeState(f.target + "/y", .removal), beforeY, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }
    }

    func testVolumeMoveByteProgressEdgeCases() async throws {
        let mb: Int64 = 1_048_576
        let noConflict: CopyConflictResolver = { _, _ in
            XCTFail("Unexpected conflict")
            return CopyConflictDecision(choice: .skip)
        }

        // (a) source/a 2 MB, source/b 3 MB, b exists in target and is skipped
        do {
            let desc = "T5(a)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 2, byte: 0x41)
            try Self.writeRealBytes(f.source + "/b", megabytes: 3, byte: 0x42)
            try put(f.target + "/b", "existing-b")
            let beforeA = try treeState(f.source + "/a", .copied)
            let beforeSourceB = try treeState(f.source + "/b")
            let beforeTargetB = try treeState(f.target + "/b")
            let reports = ReportLog()
            let reportsDuringA = LockedBox<[FileOperationProgress]>()
            let removeReports = ReportLog()
            f.fault = { event, _, _ in
                if event == "beforeRemoveSource", let last = reports.values.last { removeReports.add(last) }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: { _, _ in
                reportsDuringA.set(reports.values)
                return CopyConflictDecision(choice: .skip)
            }) { reports.add($0) }
            let all = reports.values
            let duringA = try XCTUnwrap(reportsDuringA.value, desc)
            XCTAssertFalse(duringA.isEmpty, desc)
            XCTAssertTrue(duringA.allSatisfy { $0.totalBytes == 5 * mb }, "\(desc): totals while copying a were not all 5 MB")
            assertProgressProperties(all, desc)
            XCTAssertEqual(removeReports.values, [expectedMoveReport(1, 2, bytes: 2 * mb, totalBytes: 2 * mb)], desc)
            XCTAssertEqual(removeReports.values.first.flatMap(mutationFraction), 0.999, desc)
            XCTAssertEqual(all.last, expectedMoveReport(2, 2, bytes: 2 * mb, totalBytes: 2 * mb), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), ["b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.source + "/b"), beforeSourceB, desc)
            XCTAssertEqual(try treeState(f.target + "/b"), beforeTargetB, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (b) empty source/a, source/b 3 MB skipped in the same way
        do {
            let desc = "T5(b)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/a", "")
            try Self.writeRealBytes(f.source + "/b", megabytes: 3, byte: 0x42)
            try put(f.target + "/b", "existing-b")
            let beforeA = try treeState(f.source + "/a", .copied)
            let beforeSourceB = try treeState(f.source + "/b")
            let beforeTargetB = try treeState(f.target + "/b")
            let reports = ReportLog()
            let afterA = LockedBox<FileOperationProgress>()
            let removeReports = ReportLog()
            f.fault = { event, _, _ in
                if event == "beforeRemoveSource", let last = reports.values.last { removeReports.add(last) }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: { _, _ in
                if let last = reports.values.last { afterA.set(last) }
                return CopyConflictDecision(choice: .skip)
            }) { reports.add($0) }
            let all = reports.values
            assertProgressProperties(all, desc)
            XCTAssertEqual(afterA.value, expectedMoveReport(0, 2, bytes: 0, totalBytes: 3 * mb), desc)
            XCTAssertEqual(removeReports.values, [expectedMoveReport(1, 2)], desc)
            XCTAssertEqual(all.last, expectedMoveReport(2, 2), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), ["b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.source + "/b"), beforeSourceB, desc)
            XCTAssertEqual(try treeState(f.target + "/b"), beforeTargetB, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (c) Replace of one 2 MB file in all three exchange modes with useIsolatedTrash
        for mode in [CrossVolumeFixture.ExchangeMode.atomic, .hfs, .fat] {
            let desc = "T5(c) \(mode.rawValue)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            f.exchangeMode = mode
            f.useIsolatedTrash = true
            try Self.writeRealBytes(f.source + "/item", megabytes: 2, byte: 0x52)
            try put(f.target + "/item", "original-item")
            let beforeSource = try treeState(f.source + "/item", .copied)
            let beforeTarget = try treeState(f.target + "/item", .removal)
            let reports = ReportLog()
            let atTrash = LockedBox<FileOperationProgress>()
            let atFinishing = LockedBox<FileOperationProgress>()
            let atRemove = LockedBox<FileOperationProgress>()
            f.trashHook = { _, _ in
                if let last = reports.values.last { atTrash.set(last) }
            }
            f.fault = { event, _, _ in
                guard let last = reports.values.last else { return }
                if event == "beforeFinishing" { atFinishing.set(last) }
                if event == "beforeRemoveSource" { atRemove.set(last) }
            }
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in
                CopyConflictDecision(choice: .replace)
            }) { reports.add($0) }
            let all = reports.values
            let full = expectedMoveReport(0, 1, bytes: 2 * mb, totalBytes: 2 * mb)
            assertProgressProperties(all, desc)
            XCTAssertEqual(atTrash.value, full, desc)
            XCTAssertEqual(atFinishing.value, full, desc)
            XCTAssertEqual(atRemove.value, full, desc)
            XCTAssertEqual(all.last, expectedMoveReport(1, 1, bytes: 2 * mb, totalBytes: 2 * mb), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["item"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), ["item"], desc)
            XCTAssertEqual(try treeState(f.target + "/item", .copied), beforeSource, desc)
            XCTAssertEqual(try treeState(f.trash + "/item", .removal), beforeTarget, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (d) Keep Both of one 2 MB file
        do {
            let desc = "T5(d)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/item", megabytes: 2, byte: 0x4B)
            try put(f.target + "/item", "existing-item")
            let beforeSource = try treeState(f.source + "/item", .copied)
            let beforeTarget = try treeState(f.target + "/item")
            let reports = ReportLog()
            let atRemove = LockedBox<FileOperationProgress>()
            f.fault = { event, _, _ in
                if event == "beforeRemoveSource", let last = reports.values.last { atRemove.set(last) }
            }
            try await f.move([f.url("source/item")], resolveConflict: { _, _ in
                CopyConflictDecision(choice: .keepBoth)
            }) { reports.add($0) }
            let all = reports.values
            assertProgressProperties(all, desc)
            XCTAssertEqual(atRemove.value, expectedMoveReport(0, 1, bytes: 2 * mb, totalBytes: 2 * mb), desc)
            XCTAssertEqual(all.last, expectedMoveReport(1, 1, bytes: 2 * mb, totalBytes: 2 * mb), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["item", "item (2)"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/item"), beforeTarget, desc)
            XCTAssertEqual(try treeState(f.target + "/item (2)", .copied), beforeSource, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (e) two empty files and a link
        do {
            let desc = "T5(e)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/e1", "")
            try put(f.source + "/e2", "")
            XCTAssertEqual(symlink("e1", f.source + "/link"), 0, desc)
            let beforeE1 = try treeState(f.source + "/e1", .copied)
            let beforeE2 = try treeState(f.source + "/e2", .copied)
            let beforeLink = try treeState(f.source + "/link", .copied)
            let reports = ReportLog()
            let removeReports = ReportLog()
            f.fault = { event, _, _ in
                if event == "beforeRemoveSource", let last = reports.values.last { removeReports.add(last) }
            }
            try await f.move([f.url("source/e1"), f.url("source/e2"), f.url("source/link")], resolveConflict: noConflict) {
                reports.add($0)
            }
            let all = reports.values
            XCTAssertFalse(all.isEmpty, desc)
            XCTAssertTrue(all.allSatisfy { $0.completedBytes == nil && $0.totalBytes == nil }, "\(desc): unexpected byte report")
            assertProgressProperties(all, desc)
            XCTAssertEqual(removeReports.values.map(\.completed), [0, 1, 2], desc)
            XCTAssertEqual(all.last, expectedMoveReport(3, 3), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["e1", "e2", "link"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/e1", .copied), beforeE1, desc)
            XCTAssertEqual(try treeState(f.target + "/e2", .copied), beforeE2, desc)
            XCTAssertEqual(try treeState(f.target + "/link", .copied), beforeLink, desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (f) file grows between planning and its listing: a 1 MB, b 1 MB -> b grows to 2 MB via O_APPEND
        do {
            let desc = "T5(f)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 1, byte: 0x41)
            try Self.writeRealBytes(f.source + "/b", megabytes: 1, byte: 0x42)
            let beforeA = try treeState(f.source + "/a", .copied)
            let expectedB = LockedBox<[String: String]>()
            let reports = ReportLog()
            let firstRemove = LockedBox<FileOperationProgress>()
            let grew = OnceFlag()
            let firstRemoveFlag = OnceFlag()
            let pathB = f.source + "/b"
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", source.lastPathComponent == "a", grew.claim() {
                    try Self.appendRealBytes(pathB, megabytes: 1, byte: 0x43)
                    expectedB.set(try treeState(pathB, .copied))
                } else if event == "beforeRemoveSource", firstRemoveFlag.claim(), let last = reports.values.last {
                    firstRemove.set(last)
                }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: noConflict) { reports.add($0) }
            let all = reports.values
            XCTAssertTrue(grew.isClaimed, desc)
            assertProgressProperties(all, desc)
            XCTAssertTrue(all.allSatisfy { $0.totalBytes == 2 * mb }, "\(desc): not all totals were 2 MB")
            XCTAssertEqual(all.compactMap(\.completedBytes).max(), 2 * mb, desc)
            XCTAssertEqual(firstRemove.value, expectedMoveReport(0, 2, bytes: 2 * mb, totalBytes: 2 * mb), desc)
            XCTAssertEqual(try status(f.target + "/b").st_size, 2 * mb, desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), try XCTUnwrap(expectedB.value, desc), desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (g) as (f), but b is empty and grows to 1 MB via O_APPEND
        do {
            let desc = "T5(g)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 1, byte: 0x41)
            try put(f.source + "/b", "")
            let beforeA = try treeState(f.source + "/a", .copied)
            let expectedB = LockedBox<[String: String]>()
            let reports = ReportLog()
            let grew = OnceFlag()
            let pathB = f.source + "/b"
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", source.lastPathComponent == "a", grew.claim() {
                    try Self.appendRealBytes(pathB, megabytes: 1, byte: 0x44)
                    expectedB.set(try treeState(pathB, .copied))
                }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: noConflict) { reports.add($0) }
            let all = reports.values
            XCTAssertTrue(grew.isClaimed, desc)
            assertProgressProperties(all, desc)
            XCTAssertTrue(all.allSatisfy { $0.totalBytes == 1 * mb }, "\(desc): not all totals were 1 MB")
            XCTAssertEqual(all.compactMap(\.completedBytes).max(), 1 * mb, desc)
            XCTAssertEqual(try status(f.target + "/b").st_size, 1 * mb, desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), try XCTUnwrap(expectedB.value, desc), desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (h) as (f), but b shrinks from 3 MB to 1 MB with ftruncate
        do {
            let desc = "T5(h)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 1, byte: 0x41)
            try Self.writeRealBytes(f.source + "/b", megabytes: 3, byte: 0x45)
            let beforeA = try treeState(f.source + "/a", .copied)
            let expectedB = LockedBox<[String: String]>()
            let reports = ReportLog()
            let firstRemove = LockedBox<FileOperationProgress>()
            let shrank = OnceFlag()
            let firstRemoveFlag = OnceFlag()
            let pathB = f.source + "/b"
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", source.lastPathComponent == "a", shrank.claim() {
                    try Self.truncateRealBytes(pathB, toMegabytes: 1)
                    expectedB.set(try treeState(pathB, .copied))
                } else if event == "beforeRemoveSource", firstRemoveFlag.claim(), let last = reports.values.last {
                    firstRemove.set(last)
                }
            }
            try await f.move([f.url("source/a"), f.url("source/b")], resolveConflict: noConflict) { reports.add($0) }
            let all = reports.values
            XCTAssertTrue(shrank.isClaimed, desc)
            assertProgressProperties(all, desc)
            XCTAssertTrue(all.allSatisfy { $0.totalBytes == 4 * mb }, "\(desc): not all totals were 4 MB")
            XCTAssertEqual(firstRemove.value, expectedMoveReport(0, 2, bytes: 4 * mb, totalBytes: 4 * mb), desc)
            XCTAssertEqual(try status(f.target + "/b").st_size, 1 * mb, desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), beforeA, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), try XCTUnwrap(expectedB.value, desc), desc)
            XCTAssertTrue(f.history.canUndo, desc)
        }

        // (i) source/a 1 MB and folder source/locked with a file and mode 0000
        do {
            let desc = "T5(i)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try Self.writeRealBytes(f.source + "/a", megabytes: 1, byte: 0x41)
            let lockedDir = f.source + "/locked"
            XCTAssertEqual(mkdir(lockedDir, 0o755), 0, desc)
            try put(lockedDir + "/inside", "secret")
            let beforeA = try treeState(f.source + "/a")
            XCTAssertEqual(chmod(lockedDir, 0o000), 0, desc)
            defer { _ = chmod(lockedDir, 0o755) }
            let reports = ReportLog()
            let copiedA = OnceFlag()
            f.fault = { event, source, _ in
                if event == "beforeVolumeCopy", source.lastPathComponent == "a" { _ = copiedA.claim() }
            }
            let error = await f.error {
                try await f.move([f.url("source/a"), f.url("source/locked")], resolveConflict: noConflict) {
                    reports.add($0)
                }
            }
            let all = reports.values
            let byteReports = all.filter { $0.totalBytes != nil }
            XCTAssertTrue(copiedA.isClaimed, desc)
            XCTAssertFalse(byteReports.isEmpty, desc)
            XCTAssertTrue(byteReports.allSatisfy { $0.totalBytes == 1 * mb }, "\(desc): byte reports did not all have total 1 MB")
            XCTAssertEqual(text(error), text(FileManagerError.readFailed(f.url("source/locked"), EACCES)), desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), ["a", "locked"], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.source + "/a"), beforeA, desc)
            XCTAssertFalse(f.history.canUndo, desc)
        }
    }

    func testMoveProgressPlansOnlyOtherVolumes() throws {
        let root = try fixtureRoot()
        let filePath = root.path + "/file"
        let folderPath = root.path + "/folder"
        let linkPath = root.path + "/link"
        let lockedPath = root.path + "/locked"
        let missingURL = URL(exactPath: root.path + "/missing")

        try put(filePath, String(repeating: "a", count: 1_234))
        XCTAssertEqual(mkdir(folderPath, 0o755), 0)
        try put(folderPath + "/one", String(repeating: "b", count: 200))
        try put(folderPath + "/two", String(repeating: "c", count: 300))
        XCTAssertEqual(symlink("file", linkPath), 0)
        XCTAssertEqual(mkdir(lockedPath, 0o755), 0)
        try put(lockedPath + "/inner", String(repeating: "d", count: 400))
        XCTAssertEqual(chmod(lockedPath, 0o000), 0)
        defer { _ = chmod(lockedPath, 0o755) }

        let fileURL = URL(exactPath: filePath)
        let folderURL = URL(exactPath: folderPath)
        let linkURL = URL(exactPath: linkPath)
        let lockedURL = URL(exactPath: lockedPath)
        let realDevice = try status(filePath).st_dev
        let otherDevice = realDevice &+ 1

        // Same real device plans nothing.
        let sameVolume = MoveProgress(totalItems: 4)
        try sameVolume.planInitial(sources: [fileURL, folderURL, linkURL, lockedURL], targetDevice: realDevice)
        XCTAssertEqual(sameVolume.totalBytes, 0, "same device")
        XCTAssertEqual((0..<4).map { sameVolume.plannedSize(at: $0) }, [nil, nil, nil, nil], "same device planned")

        // Another device plans file, folder (2 files), link (0), unreadable folder (0) with exact sum.
        let otherVolume = MoveProgress(totalItems: 4)
        try otherVolume.planInitial(sources: [fileURL, folderURL, linkURL, lockedURL], targetDevice: otherDevice)
        XCTAssertEqual((0..<4).map { otherVolume.plannedSize(at: $0) }, [1_234, 500, 0, 0], "other device planned")
        XCTAssertEqual(otherVolume.totalBytes, 1_734, "other device sum")

        // Missing source and missing target device plan nothing.
        let missingSource = MoveProgress(totalItems: 1)
        try missingSource.planInitial(sources: [missingURL], targetDevice: otherDevice)
        XCTAssertEqual(missingSource.totalBytes, 0, "missing source")
        XCTAssertNil(missingSource.plannedSize(at: 0), "missing source planned")

        let missingTarget = MoveProgress(totalItems: 1)
        try missingTarget.planInitial(sources: [fileURL], targetDevice: nil)
        XCTAssertEqual(missingTarget.totalBytes, 0, "missing target device")
        XCTAssertNil(missingTarget.plannedSize(at: 0), "missing target device planned")

        // Cancelled control throws CancellationError only when there is an item to measure.
        let control = LocalTransferControl()
        defer { control.resume(); control.cancel() }
        control.cancel()
        try LocalTransferControl.$current.withValue(control) {
            try MoveProgress(totalItems: 1).planInitial(sources: [fileURL], targetDevice: realDevice)
            try MoveProgress(totalItems: 1).planInitial(sources: [fileURL], targetDevice: nil)
            try MoveProgress(totalItems: 1).planInitial(sources: [missingURL], targetDevice: otherDevice)
            let err = thrown {
                try MoveProgress(totalItems: 1).planInitial(sources: [fileURL], targetDevice: otherDevice)
            }
            XCTAssertTrue(err is CancellationError, "cancelled with item to measure: \(text(err))")
        }

        // itemSizes(in:onEntry:) matches without onEntry, calls once per folder entry, and throws CancellationError.
        let baselineSizes = try FileOperationEngine.itemSizes(in: folderURL)
        var entryCount = 0
        let hookedSizes = try FileOperationEngine.itemSizes(in: folderURL, onEntry: { entryCount += 1 })
        XCTAssertEqual(hookedSizes, baselineSizes, "itemSizes equality")
        XCTAssertEqual(entryCount, 2, "itemSizes onEntry count")
        let cancelErr = thrown {
            _ = try FileOperationEngine.itemSizes(in: folderURL, onEntry: { throw CancellationError() })
        }
        XCTAssertTrue(cancelErr is CancellationError, "itemSizes cancellation: \(text(cancelErr))")

        // Overflow clamping to Int64.max and exact subtraction restoring the earlier total.
        let overflow = MoveProgress(totalItems: 3)
        overflow.plan(index: 0, size: Int64.max - 100)
        overflow.plan(index: 1, size: 500)
        XCTAssertEqual(overflow.totalBytes, Int64.max, "overflow total clamped")
        XCTAssertEqual(overflow.plannedSize(at: 1), 100, "overflow planned clamped")
        let afterSubtract = overflow.finishWithoutCopy(at: 1)
        XCTAssertEqual(overflow.totalBytes, Int64.max - 100, "subtract restores earlier total")
        XCTAssertEqual(afterSubtract.totalBytes, Int64.max - 100, "subtract report total")
    }

    // MARK: G3c — AppModel, Cancel button, result and Quit

    func testAppModelCannotCancelWhileFinishing() async throws {
        struct BeforeSnapshot: Sendable {
            let hasControl: Bool
            let supportsPause: Bool?
            let isFinishing: Bool?
            let transferPause: LocalTransferControl.Phase?
        }
        struct AfterSnapshot: Sendable {
            let firstIsCancelling: Bool?
            let firstTaskCancelled: Bool?
            let reachedFinishing: Bool
            let secondIsFinishing: Bool?
            let secondTransferPause: LocalTransferControl.Phase?
            let secondIsCancelling: Bool?
            let secondControlPhase: LocalTransferControl.Phase?
            let secondTaskCancelled: Bool?
        }

        for supportsPause in [true, false] {
            let desc = "T7 supportsPause=\(supportsPause)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/a", "data-a-\(supportsPause)")
            try put(f.source + "/b", "data-b-\(supportsPause)")
            let expectedA = try treeState(f.source + "/a", .copied)
            let expectedB = try treeState(f.source + "/b", .copied)
            let modelBox = LockedBox<AppModel>()
            let beforeHooked = OnceFlag()
            let afterHooked = OnceFlag()
            let beforeBox = LockedBox<BeforeSnapshot>()
            let afterBox = LockedBox<AfterSnapshot>()

            f.fault = { event, _, _ in
                if event == "beforeFinishing", beforeHooked.claim() {
                    guard let model = modelBox.value else { return }
                    let snap: BeforeSnapshot = DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            BeforeSnapshot(
                                hasControl: model.localTransferControl != nil,
                                supportsPause: model.localTransferControl?.supportsPause,
                                isFinishing: model.mutationState?.isFinishing,
                                transferPause: model.mutationState?.transferPause
                            )
                        }
                    }
                    beforeBox.set(snap)
                } else if event == "afterFinishing", afterHooked.claim() {
                    guard let model = modelBox.value else { return }
                    let (firstCancelling, firstTaskCancelled): (Bool?, Bool?) = DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            model.cancelMutation()
                            return (model.mutationState?.isCancelling, model.fileOperationTask?.isCancelled)
                        }
                    }
                    let deadline = ProcessInfo.processInfo.systemUptime + 1.0
                    var reachedFinishing = false
                    while ProcessInfo.processInfo.systemUptime < deadline {
                        let isFin = DispatchQueue.main.sync {
                            MainActor.assumeIsolated { model.mutationState?.isFinishing == true }
                        }
                        if isFin {
                            reachedFinishing = true
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    let second: (Bool?, LocalTransferControl.Phase?, Bool?, LocalTransferControl.Phase?, Bool?) = DispatchQueue.main.sync {
                        MainActor.assumeIsolated {
                            model.toggleTransferPause()
                            model.cancelMutation()
                            return (
                                model.mutationState?.isFinishing,
                                model.mutationState?.transferPause,
                                model.mutationState?.isCancelling,
                                model.localTransferControl?.phase,
                                model.fileOperationTask?.isCancelled
                            )
                        }
                    }
                    afterBox.set(AfterSnapshot(
                        firstIsCancelling: firstCancelling,
                        firstTaskCancelled: firstTaskCancelled,
                        reachedFinishing: reachedFinishing,
                        secondIsFinishing: second.0,
                        secondTransferPause: second.1,
                        secondIsCancelling: second.2,
                        secondControlPhase: second.3,
                        secondTaskCancelled: second.4
                    ))
                }
            }

            let runner = VolumeMoveModelRunner(
                operations: f.makeOperations(),
                supportsLocalTransferPause: supportsPause
            )
            let (model, _) = try await makeAppModel(for: f, runner: runner)
            modelBox.set(model)
            defer {
                model.localTransferControl?.resume()
                model.localTransferControl?.cancel()
                model.fileOperationTask?.cancel()
            }

            let request = try model.makeFileOperationRequest(
                kind: .move,
                sources: [f.url("source/a"), f.url("source/b")],
                targetDirectory: f.url("target")
            )
            model.startFileOperation(request)
            try await waitUntil("\(desc) move finished", timeout: 5) { model.mutationState == nil }

            XCTAssertTrue(beforeHooked.isClaimed, desc)
            XCTAssertTrue(afterHooked.isClaimed, desc)
            XCTAssertEqual(beforeBox.value?.hasControl, true, desc)
            XCTAssertEqual(beforeBox.value?.supportsPause, supportsPause, desc)
            XCTAssertEqual(beforeBox.value?.isFinishing, false, desc)
            XCTAssertEqual(beforeBox.value?.transferPause, supportsPause ? .running : nil, desc)

            XCTAssertEqual(afterBox.value?.firstIsCancelling, false, desc)
            XCTAssertEqual(afterBox.value?.firstTaskCancelled, false, desc)
            XCTAssertEqual(afterBox.value?.reachedFinishing, true, desc)
            XCTAssertEqual(afterBox.value?.secondIsFinishing, true, desc)
            XCTAssertNil(afterBox.value?.secondTransferPause, desc)
            XCTAssertEqual(afterBox.value?.secondIsCancelling, false, desc)
            XCTAssertEqual(afterBox.value?.secondControlPhase, .running, desc)
            XCTAssertEqual(afterBox.value?.secondTaskCancelled, false, desc)

            XCTAssertEqual(model.completedTransfers.count, 1, desc)
            XCTAssertEqual(model.completedTransfers.first?.outcome, .completed, desc)
            XCTAssertEqual(model.completedTransfers.first?.copyResults.map(\.outcome), [.moved, .moved], desc)
            XCTAssertNil(model.errorMessage, desc)
            XCTAssertNil(model.localTransferControl, desc)
            XCTAssertNil(model.mutationState, desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/a", .copied), expectedA, desc)
            XCTAssertEqual(try treeState(f.target + "/b", .copied), expectedB, desc)
            XCTAssertTrue(f.history.canUndo, desc)
            XCTAssertEqual(f.trashLog.steps, [], desc)
            XCTAssertEqual(f.removeLog.steps, ["a 0", "b 0"], desc)
        }
    }

    func testAppModelAsksTheControlBeforeItCancels() async throws {
        let f = try CrossVolumeFixture(in: fixtureRoot())
        let runner = VolumeMoveModelRunner(operations: f.makeOperations())
        let (model, _) = try await makeAppModel(for: f, runner: runner)
        var controlsToRelease: [LocalTransferControl] = []
        var tasksToCancel: [Task<Void, Never>] = []
        defer {
            for control in controlsToRelease {
                control.resume()
                control.cancel()
            }
            for task in tasksToCancel { task.cancel() }
            model.fileOperationTask?.cancel()
            model.archiveTask?.cancel()
            model.mutationState = nil
            model.localTransferControl = nil
            model.fileOperationTask = nil
            model.archiveTask = nil
        }

        func makeSleepingTask() -> Task<Void, Never> {
            let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
            tasksToCancel.append(task)
            return task
        }

        // (a) control already finished beginFinishing(), model does not know yet
        let controlA = LocalTransferControl(supportsPause: true, onPaused: {}, onFinishing: {})
        controlsToRelease.append(controlA)
        try LocalTransferControl.$current.withValue(controlA) { try LocalTransferControl.beginFinishing() }
        let taskA = makeSleepingTask()
        var stateA = MutationState(id: UUID(), progress: MutationProgress(kind: .move, completed: 0, total: 1))
        stateA.transferPause = .running
        model.mutationState = stateA
        model.localTransferControl = controlA
        model.fileOperationTask = taskA

        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, false, "T8(a) isCancelling")
        XCTAssertFalse(taskA.isCancelled, "T8(a) task cancelled")

        model.toggleTransferPause()
        XCTAssertEqual(controlA.phase, .running, "T8(a) control phase")
        XCTAssertEqual(model.mutationState?.transferPause, .running, "T8(a) transferPause")

        // (b) control is not finishing
        let controlB = LocalTransferControl(supportsPause: true, onPaused: {}, onFinishing: {})
        controlsToRelease.append(controlB)
        let taskB = makeSleepingTask()
        var stateB = MutationState(id: UUID(), progress: MutationProgress(kind: .move, completed: 0, total: 1))
        stateB.transferPause = .running
        model.mutationState = stateB
        model.localTransferControl = controlB
        model.fileOperationTask = taskB

        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, true, "T8(b) isCancelling")
        XCTAssertTrue(taskB.isCancelled, "T8(b) task cancelled")
        let finishingResult = Result {
            try LocalTransferControl.$current.withValue(controlB) { try LocalTransferControl.beginFinishing() }
        }
        switch finishingResult {
        case .success:
            XCTFail("T8(b) beginFinishing must throw CancellationError after cancelMutation")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "T8(b): \(text(error))")
        }

        // (c) isFinishing in state and no control
        let taskC = makeSleepingTask()
        var stateC = MutationState(id: UUID(), progress: MutationProgress(kind: .move, completed: 0, total: 1))
        stateC.isFinishing = true
        model.mutationState = stateC
        model.localTransferControl = nil
        model.fileOperationTask = taskC

        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, false, "T8(c) isCancelling")
        XCTAssertFalse(taskC.isCancelled, "T8(c) task cancelled")

        // (d) archiveCreate without control
        let taskD = makeSleepingTask()
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .archiveCreate, completed: 0, total: 1))
        model.localTransferControl = nil
        model.fileOperationTask = nil
        model.archiveTask = taskD

        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, true, "T8(d) isCancelling")
        XCTAssertTrue(taskD.isCancelled, "T8(d) archiveTask cancelled")
    }

    func testSuccessfulMoveIsCompletedAfterCancellation() async throws {
        // (a) direct completeMutation with isCancelling == true
        do {
            let f = try CrossVolumeFixture(in: fixtureRoot())
            let runner = VolumeMoveModelRunner(operations: f.makeOperations())
            let (model, _) = try await makeAppModel(for: f, runner: runner)
            defer {
                model.localTransferControl?.resume()
                model.localTransferControl?.cancel()
                model.fileOperationTask?.cancel()
            }
            let cases: [(desc: String, kind: MutationKind, error: Error?, expected: CompletedTransferOutcome)] = [
                ("T9(a) move without error", .move, nil, .completed),
                ("T9(a) copy without error", .copy, nil, .completed),
                ("T9(a) move with CancellationError", .move, CancellationError(), .cancelled)
            ]
            for item in cases {
                let id = UUID()
                var state = MutationState(id: id, progress: MutationProgress(kind: item.kind, completed: 1, total: 1))
                state.isCancelling = true
                model.mutationState = state
                model.completeMutation(id: id, error: item.error)
                XCTAssertEqual(model.completedTransfers.last?.outcome, item.expected, item.desc)
                XCTAssertNil(model.mutationState, item.desc)
                XCTAssertNil(model.errorMessage, item.desc)
            }
            XCTAssertEqual(model.completedTransfers.count, 3, "T9(a)")
        }

        // (b) Move Here from isolated pasteboard on one volume, target/y skipped, cancelMutation after move succeeds
        do {
            let desc = "T9(b)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/x", "data-x")
            try put(f.same + "/y", "data-y")
            try put(f.target + "/y", "existing-y")
            let expectedX = try treeState(f.same + "/x", .copied)
            let expectedY = try treeState(f.same + "/y")
            let expectedTargetY = try treeState(f.target + "/y")
            let modelBox = LockedBox<AppModel>()
            let cancellingAfterMove = LockedBox<Bool>()
            let runner = VolumeMoveModelRunner(
                operations: f.makeOperations(),
                supportsLocalTransferPause: true,
                afterMoveSucceeded: {
                    guard let model = modelBox.value else { return }
                    model.cancelMutation()
                    cancellingAfterMove.set(model.mutationState?.isCancelling == true)
                }
            )
            let (model, pasteboard) = try await makeAppModel(
                for: f, leftFolder: f.url("same"), runner: runner,
                resolveConflict: { _, _ in CopyConflictDecision(choice: .skip) }
            )
            modelBox.set(model)
            defer {
                model.localTransferControl?.resume()
                model.localTransferControl?.cancel()
                model.fileOperationTask?.cancel()
            }

            let endpoint = FileTableDropEndpoint(
                panelID: .right, tabID: model.rightPanel.id,
                directory: f.url("target"), capability: .localFilesystem
            )
            try FileClipboard.copy([f.url("same/x"), f.url("same/y")], to: pasteboard)
            let request = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
            XCTAssertTrue(model.submitClipboardFileOperation(request), desc)
            try await waitUntil("\(desc) clipboard move finished", timeout: 5) { model.mutationState == nil }

            XCTAssertEqual(cancellingAfterMove.value, true, desc)
            XCTAssertEqual(model.completedTransfers.count, 1, desc)
            XCTAssertEqual(model.completedTransfers.first?.outcome, .completed, desc)
            XCTAssertEqual(model.completedTransfers.first?.copyResults.map(\.outcome), [.moved, .skipped], desc)
            XCTAssertNil(model.errorMessage, desc)
            XCTAssertNil(model.localTransferControl, desc)
            XCTAssertNil(model.mutationState, desc)
            XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
            XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
            XCTAssertEqual(try listedNames(atPath: f.same), ["y"], desc)
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["x", "y"], desc)
            XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
            XCTAssertEqual(try treeState(f.target + "/x", .copied), expectedX, desc)
            XCTAssertEqual(try treeState(f.same + "/y"), expectedY, desc)
            XCTAssertEqual(try treeState(f.target + "/y"), expectedTargetY, desc)
            XCTAssertEqual(f.trashLog.steps, [], desc)

            let again = Result { try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move) }
            switch again {
            case .success(let next):
                XCTAssertEqual(next.sourceURLs.map(physicalPath), [physicalPath(f.url("same/y"))], desc)
            case .failure(let error):
                XCTFail("\(desc): expected remaining skipped item in pasteboard, got \(text(error))")
            }
        }
    }

    /// #179: a copy that returned without an error has published every item, even if Cancel came late.
    func testSuccessfulCopyIsCompletedAfterCancellation() async throws {
        // (a) Paste copy of x, Cancel after the copy has returned. A paste of z is queued behind it.
        do {
            let desc = "T11(a)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/x", "data-x")
            try put(f.same + "/z", "data-z")
            let expectedX = try treeState(f.same + "/x", .copied)
            let expectedZ = try treeState(f.same + "/z", .copied)
            let history = OperationHistory()
            let modelBox = LockedBox<AppModel>()
            let queuedRequest = LockedBox<ClipboardFileOperationRequest>()
            let queuedBeforeCancel = LockedBox<Bool>()
            let cancellingAfterCopy = LockedBox<Bool>()
            let runner = VolumeMoveModelRunner(
                operations: SafeFileOperations(history: history, calls: isolatedTrashCalls()),
                afterCopySucceeded: {
                    guard let model = modelBox.value, let next = queuedRequest.value else { return }
                    queuedBeforeCancel.set(model.submitClipboardFileOperation(next) && model.queuedFileOperations.count == 1)
                    model.cancelMutation()
                    cancellingAfterCopy.set(model.mutationState?.isCancelling == true)
                }
            )
            let (model, pasteboard) = try await makeAppModel(for: f, leftFolder: f.url("same"), runner: runner)
            modelBox.set(model)
            defer {
                model.localTransferControl?.resume()
                model.localTransferControl?.cancel()
                model.fileOperationTask?.cancel()
            }

            let endpoint = FileTableDropEndpoint(
                panelID: .right, tabID: model.rightPanel.id,
                directory: f.url("target"), capability: .localFilesystem
            )
            try FileClipboard.copy([f.url("same/x")], to: pasteboard)
            let first = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .copy)
            try FileClipboard.copy([f.url("same/z")], to: pasteboard)
            queuedRequest.set(try FileClipboard.request(from: pasteboard, target: endpoint, operation: .copy))
            XCTAssertTrue(model.submitClipboardFileOperation(first), desc)
            try await waitUntil("\(desc) copies finished", timeout: 10) {
                model.mutationState == nil && (model.queuedFileOperations.isEmpty || model.isFileOperationQueuePaused)
            }

            XCTAssertEqual(queuedBeforeCancel.value, true, desc)
            XCTAssertEqual(cancellingAfterCopy.value, true, desc)
            let row = try XCTUnwrap(model.completedTransfers.first, desc)
            XCTAssertEqual(row.outcome, .completed, desc)
            XCTAssertEqual(row.copyResults.map(\.outcome), [.copied], desc)
            XCTAssertNotNil(row.originTransferID, desc)
            XCTAssertTrue(row.canUndo(in: history), desc)
            XCTAssertFalse(model.isFileOperationQueuePaused, desc)
            XCTAssertEqual(model.queuedFileOperations.count, 0, desc)
            XCTAssertEqual(model.completedTransfers.map(\.outcome), [.completed, .completed], desc)
            XCTAssertEqual(model.completedTransfers.last?.copyResults.map(\.outcome), [.copied], desc)
            XCTAssertNil(model.errorMessage, desc)
            XCTAssertNil(model.localTransferControl, desc)
            XCTAssertEqual(try listedNames(atPath: f.same).sorted(), ["x", "z"], desc)
            XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["x", "z"], desc)
            XCTAssertEqual(try treeState(f.target + "/x", .copied), expectedX, desc)
            XCTAssertEqual(try treeState(f.target + "/z", .copied), expectedZ, desc)
        }

        // (b) Folder copy from the comparison, Cancel after the batch has returned.
        do {
            let desc = "T11(b)"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.same + "/w", "data-w")
            let expectedW = try treeState(f.same + "/w", .contents)
            let history = OperationHistory()
            let modelBox = LockedBox<AppModel>()
            let cancellingAfterCopy = LockedBox<Bool>()
            let runner = VolumeMoveModelRunner(
                operations: SafeFileOperations(history: history, calls: isolatedTrashCalls()),
                afterCopySucceeded: {
                    guard let model = modelBox.value else { return }
                    model.cancelMutation()
                    cancellingAfterCopy.set(model.mutationState?.isCancelling == true)
                }
            )
            let (model, _) = try await makeAppModel(
                for: f, leftFolder: f.url("same"), runner: runner, grantsFolderComparisonAccess: true)
            modelBox.set(model)
            defer { model.fileOperationTask?.cancel() }

            model.startFolderComparison()
            try await waitUntil("\(desc) comparison") { !model.isFolderComparisonRunning }
            model.beginFolderCopy()
            model.chooseFolderCopyDirection(.leftToRight)
            try await waitUntil("\(desc) preview") {
                if case .preview = model.folderComparisonPresentation?.copyFlow { return true }
                return false
            }
            model.confirmFolderCopyPlan()
            try await waitUntil("\(desc) folder copy finished", timeout: 10) {
                model.mutationState == nil && model.folderCopyTask == nil && !model.completedTransfers.isEmpty
            }

            XCTAssertEqual(cancellingAfterCopy.value, true, desc)
            let row = try XCTUnwrap(model.completedTransfers.first, desc)
            XCTAssertEqual(row.outcome, .completed, desc)
            XCTAssertNotNil(row.originTransferID, desc)
            XCTAssertTrue(row.canUndo(in: history), desc)
            XCTAssertEqual(model.folderComparisonPresentation?.copyFlow, .completed(1, 0), desc)
            XCTAssertFalse(model.isFileOperationQueuePaused, desc)
            XCTAssertNil(model.errorMessage, desc)
            XCTAssertEqual(try listedNames(atPath: f.target), ["w"], desc)
            XCTAssertEqual(try treeState(f.target + "/w", .contents), expectedW, desc)
        }
    }

    func testQuitWaitsWhileAMoveIsFinishing() async throws {
        struct QuitSnapshot: Sendable {
            let isCancelling: Bool?
            let hasRunningFileChange: Bool
        }

        for failSecondRemoval in [false, true] {
            let desc = failSecondRemoval ? "T10(b) second removal EIO" : "T10(a) success"
            let f = try CrossVolumeFixture(in: fixtureRoot())
            try put(f.source + "/a", "quit-a-\(failSecondRemoval)")
            try put(f.source + "/b", "quit-b-\(failSecondRemoval)")
            let expectedA = try treeState(f.source + "/a", .copied)
            let expectedB = try treeState(f.source + "/b", .copied)
            let beforeB = try treeState(f.source + "/b")
            if failSecondRemoval {
                f.removeHook = { step, _, _, _ in step == 2 ? EIO : nil }
            }
            let modelBox = LockedBox<AppModel>()
            let hooked = OnceFlag()
            let quitBox = LockedBox<QuitSnapshot>()

            f.fault = { event, _, _ in
                guard event == "afterFinishing", hooked.claim() else { return }
                guard let model = modelBox.value else { return }
                let snap: QuitSnapshot = DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        model.quitFailures = []
                        model.cancelFileChangesForQuit()
                        return QuitSnapshot(
                            isCancelling: model.mutationState?.isCancelling,
                            hasRunningFileChange: model.hasRunningFileChange
                        )
                    }
                }
                quitBox.set(snap)
            }

            let runner = VolumeMoveModelRunner(
                operations: f.makeOperations(),
                supportsLocalTransferPause: true
            )
            let (model, _) = try await makeAppModel(for: f, runner: runner)
            modelBox.set(model)
            defer {
                model.localTransferControl?.resume()
                model.localTransferControl?.cancel()
                model.fileOperationTask?.cancel()
            }

            let request = try model.makeFileOperationRequest(
                kind: .move,
                sources: [f.url("source/a"), f.url("source/b")],
                targetDirectory: f.url("target")
            )
            model.startFileOperation(request)
            try await waitUntil("\(desc) move finished", timeout: 5) {
                model.mutationState == nil && !model.hasRunningFileChange
            }
            let canQuit = model.finishQuit()

            XCTAssertTrue(hooked.isClaimed, desc)
            XCTAssertEqual(quitBox.value?.isCancelling, false, desc)
            XCTAssertEqual(quitBox.value?.hasRunningFileChange, true, desc)
            XCTAssertNil(model.localTransferControl, desc)
            XCTAssertNil(model.mutationState, desc)
            XCTAssertEqual(model.completedTransfers.count, 1, desc)
            XCTAssertEqual(f.trashLog.steps, [], desc)
            XCTAssertEqual(f.removeLog.steps, ["a 0", "b 0"], desc)

            if !failSecondRemoval {
                XCTAssertTrue(canQuit, desc)
                XCTAssertNil(model.errorMessage, desc)
                XCTAssertEqual(model.completedTransfers.first?.outcome, .completed, desc)
                XCTAssertEqual(model.completedTransfers.first?.copyResults.map(\.outcome), [.moved, .moved], desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.target + "/a", .copied), expectedA, desc)
                XCTAssertEqual(try treeState(f.target + "/b", .copied), expectedB, desc)
                XCTAssertTrue(f.history.canUndo, desc)
            } else {
                XCTAssertFalse(canQuit, desc)
                XCTAssertNotNil(model.errorMessage, desc)
                XCTAssertFalse(model.isQuitting, desc)
                XCTAssertEqual(model.completedTransfers.first?.outcome, .failed, desc)
                XCTAssertEqual(model.completedTransfers.first?.failureDisposition, .partialUncertain, desc)
                XCTAssertEqual(try listedNames(atPath: f.root.path), ["same", "source", "target", "trash"], desc)
                XCTAssertEqual(try listedNames(atPath: f.source), ["b"], desc)
                XCTAssertEqual(try listedNames(atPath: f.same), [], desc)
                XCTAssertEqual(try listedNames(atPath: f.target).sorted(), ["a", "b"], desc)
                XCTAssertEqual(try listedNames(atPath: f.trash), [], desc)
                XCTAssertEqual(try treeState(f.source + "/b"), beforeB, desc)
                XCTAssertEqual(try treeState(f.target + "/a", .copied), expectedA, desc)
                XCTAssertEqual(try treeState(f.target + "/b", .copied), expectedB, desc)
                XCTAssertFalse(f.history.canUndo, desc)
            }
        }
    }

    private func makeAppModel(
        for fixture: CrossVolumeFixture,
        leftFolder: URL? = nil,
        runner: any FileOperationRunning,
        resolveConflict: @escaping CopyConflictResolver = { _, _ in
            XCTFail("Unexpected conflict")
            return CopyConflictDecision(choice: .cancel)
        },
        grantsFolderComparisonAccess: Bool = false
    ) async throws -> (model: AppModel, pasteboard: NSPasteboard) {
        failOnPrompt()
        let defaults = try isolatedTestDefaults().defaults
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RCVolumeMove-\(UUID())"))
        addTeardownBlock { @MainActor in
            pasteboard.releaseGlobally()
        }
        defaults.set(false, forKey: "confirmCopyAndMove")
        let grantAccess: FolderComparisonPermissionRequester = { url, _ in .granted(url) }
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: defaults,
            fileOperationRunner: runner,
            fileClipboardPasteboard: pasteboard,
            copyConflictResolver: resolveConflict,
            folderComparisonPermissionRequester: grantsFolderComparisonAccess ? grantAccess : nil
        )
        model.leftPanel.navigate(to: leftFolder ?? fixture.url("source"))
        model.rightPanel.navigate(to: fixture.url("target"))
        try await waitUntil("panels", timeout: 5) { !model.leftPanel.isLoading && !model.rightPanel.isLoading }
        return (model, pasteboard)
    }

    private func expectedMoveReport(
        _ completed: Int, _ total: Int, bytes: Int64? = nil, totalBytes: Int64? = nil
    ) -> FileOperationProgress {
        FileOperationProgress(
            kind: .move, completed: completed, total: total,
            completedBytes: bytes, totalBytes: totalBytes)
    }

    private func mutationFraction(of report: FileOperationProgress) -> Double? {
        MutationProgress(
            kind: .move, completed: report.completed, total: report.total,
            completedBytes: report.completedBytes, totalBytes: report.totalBytes
        ).fraction
    }

    private func assertProgressProperties(_ reports: [FileOperationProgress], _ desc: String) {
        let bytes = reports.compactMap(\.completedBytes)
        XCTAssertEqual(bytes, bytes.sorted(), "\(desc): P(1) bytes decreased")
        let exceeded = reports.first { report in
            guard let completed = report.completedBytes, let total = report.totalBytes else { return false }
            return completed > total
        }
        XCTAssertNil(exceeded, "\(desc): P(2) bytes exceeded total: \(String(describing: exceeded))")
        let completed = reports.map(\.completed)
        XCTAssertEqual(completed, completed.sorted(), "\(desc): P(3) completed items decreased")
        let earlyOne = reports.dropLast().first { (mutationFraction(of: $0) ?? 1) >= 1 }
        XCTAssertNil(earlyOne, "\(desc): P(4) fraction reached 1 before last removal: \(String(describing: earlyOne))")
    }

    private nonisolated static func writeRealBytes(_ path: String, megabytes: Int, byte: UInt8) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try writeChunks(to: fd, megabytes: megabytes, byte: byte)
    }

    private nonisolated static func appendRealBytes(_ path: String, megabytes: Int, byte: UInt8) throws {
        let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try writeChunks(to: fd, megabytes: megabytes, byte: byte)
    }

    private nonisolated static func truncateRealBytes(_ path: String, toMegabytes megabytes: Int) throws {
        let fd = open(path, O_WRONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard ftruncate(fd, off_t(megabytes) * off_t(1_048_576)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private nonisolated static func writeChunks(to fd: Int32, megabytes: Int, byte: UInt8) throws {
        let chunk = Data(repeating: byte, count: 1_048_576)
        for _ in 0..<megabytes {
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = write(fd, base.advanced(by: written), raw.count - written)
                    guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    written += count
                }
            }
        }
    }

    private func fixture() throws -> TreeMove {
        let root = try fixtureRoot()
        for name in ["source", "target"] { XCTAssertEqual(mkdir(root.path + "/" + name, 0o755), 0) }
        return try TreeMove(root: root, from: URL(exactPath: root.path + "/source"), to: URL(exactPath: root.path + "/target"))
    }

    /// The order of a batch: both lists are still the same, then the copies are written, and only
    /// then the sources are removed. At the end the copies are removed in the same way.
    private func flushAndRemove(_ sources: [VerifiedTree], _ copies: [VerifiedTree], _ move: TreeMove, _ description: String) throws {
        try FileOperationEngine.flush(copies, calls: move.calls)
        for trees in [sources, copies] {
            for tree in trees {
                var links: Set<FileObjectIdentity> = []
                try tree.requireUnchanged()
                try tree.remove(removedLinks: &links, calls: move.calls)
            }
            if trees.first === sources.first {
                for copy in copies { try copy.requireUnchanged() }
                XCTAssertEqual(try listedNames(atPath: move.source.url.path), [], description)
            }
        }
        XCTAssertEqual(try listedNames(atPath: move.target.url.path), [], description)
    }
}

/// Runs the parts of a move from one folder to another, in the same way as the whole move will.
final class TreeMove {
    let root: URL
    let source: FileExchange.Directory, target: FileExchange.Directory
    let sourceVolume: VerifiedTree.Volume, targetVolume: VerifiedTree.Volume
    /// No clone and no Trash may ever be used.
    var calls = FileOperationCalls(
        clone: { _, _, _ in XCTFail("A move never clones"); return ENOTSUP },
        trash: { _ in XCTFail("The Trash must not be used"); throw Injected() })
    private(set) var created: [CreatedCopyItem] = []

    var item: String { source.url.path + "/item" }
    var copy: String { target.url.path + "/item" }

    init(root: URL, from source: URL, to target: URL) throws {
        self.root = root
        self.source = try FileExchange.Directory(source, expected: nil)
        self.target = try FileExchange.Directory(target, expected: nil)
        sourceVolume = try VerifiedTree.Volume(of: self.source)
        targetVolume = try VerifiedTree.Volume(of: self.target)
    }

    func list(_ name: String = "item", requiresRemoval: Bool = true) throws -> VerifiedTree {
        try VerifiedTree(name, in: source, on: sourceVolume, requiresRemoval: requiresRemoval)
    }

    func listCopy(of tree: VerifiedTree) throws -> VerifiedTree {
        try VerifiedTree(tree.name, in: target, on: targetVolume, like: tree)
    }

    func copy(_ tree: VerifiedTree, on volume: VerifiedTree.Volume? = nil,
              progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }) throws -> VerifiedTree {
        created = []
        return try FileOperationEngine.copyMoved(
            tree, to: tree.name, in: target, on: volume ?? targetVolume, index: 0, count: 1, byteOffset: 0,
            totalBytes: tree.size > 0 ? tree.size : nil, calls: calls, created: &created, progress: progress)
    }

    /// Only the shared copy with its parameter for a move
    func copyWithoutVerifying(_ tree: VerifiedTree) throws {
        created = []
        let destination = URL(exactPath: target.url.path + "/" + tree.name)
        if tree.root.kind == mode_t(S_IFDIR) {
            try FileOperationEngine.copyDirectory(
                tree.url, to: destination, index: 0, count: 1, byteOffset: 0, totalBytes: max(tree.size, 1), itemSizes: [:],
                quarantine: nil, moved: tree, calls: calls, created: &created, progress: { _ in })
        } else {
            try FileOperationEngine.copyRegularFile(
                tree.url, to: destination, size: tree.size, index: 0, count: 1, byteOffset: 0, totalBytes: max(tree.size, 1),
                quarantine: nil, prepared: nil, moved: tree, calls: calls, created: &created, progress: { _ in })
        }
    }

    /// The same cleanup of an incomplete copy as in the whole move
    func discardCopy() -> Bool {
        guard let identity = try? target.identity() else { return false }
        return FileOperationEngine.removeCreated(created, in: target.url, identity: identity, listsFolders: true)
    }

    /// Records every removal. The hook returns a code to use instead of the system call, or nil.
    func recordRemovals(_ hook: @escaping @Sendable (_ step: Int, _ folder: Int32, _ name: String, _ flags: Int32) -> Int32?
                            = { _, _, _, _ in nil }) -> StepLog {
        let log = StepLog(), source = source.url.path
        calls.remove = { folder, name, flags in
            let place = String((path(of: folder) + "/" + name).dropFirst(source.count + 1))
            let step = log.add("\(escaped(place)) \(flags)", name)
            return hook(step, folder, name, flags) ?? (unlinkat(folder, name, flags) == 0 ? 0 : errno)
        }
        return log
    }
}

/// Runs `SafeFileOperations.moveAsync` with forced `EXDEV` only between `source` and `target`.
/// Items in `same` rename directly into `target` (same volume). Never touches the real Trash.
@MainActor
private final class CrossVolumeFixture {
    enum ExchangeMode: String, Sendable {
        case atomic
        case hfs
        case fat
    }

    let root: URL
    let source: String, same: String, target: String, trash: String
    var extraCrossSources: [String] = []
    var extraCrossTargets: [String] = []
    var useIsolatedTrash = false
    var exchangeMode: ExchangeMode = .atomic
    let history = OperationHistory()
    private(set) var lastUndo: UndoItem?
    private(set) var results: [CopyItemResult] = []
    let flushLog = StepLog(), removeLog = StepLog(), trashLog = StepLog()
    var fault: FileOperationFault?
    var swapHook: (@Sendable (URL, URL) -> Int32?)?
    var renameExclusivelyHook: (@Sendable (Int32, String, Int32, String) -> Int32?)?
    var renameHook: (@Sendable (Int32, String, Int32, String) -> Int32?)?
    var removeHook: (@Sendable (_ step: Int, _ folder: Int32, _ name: String, _ flags: Int32) -> Int32?)?
    var flushHook: (@Sendable (_ descriptor: Int32, _ isFull: Bool) -> Int32?)?
    var trashHook: (@Sendable (_ step: Int, _ item: URL) throws -> Void)?

    init(in root: URL) throws {
        self.root = root
        source = root.path + "/source"
        same = root.path + "/same"
        target = root.path + "/target"
        trash = root.path + "/trash"
        for folder in [source, same, target, trash] { XCTAssertEqual(mkdir(folder, 0o755), 0, folder) }
    }

    nonisolated func url(_ relative: String) -> URL { URL(exactPath: root.path + "/" + relative) }

    private nonisolated static func resolved(_ folder: Int32, _ name: String) -> String {
        let raw = folder == AT_FDCWD ? name : path(of: folder) + "/" + name
        return FileDropPlanner.physicalSystemAliasURL(URL(exactPath: raw)).path
    }

    private nonisolated static func isUnder(_ candidate: String, _ folder: String) -> Bool {
        candidate == folder || candidate.hasPrefix(folder + "/")
    }

    private var calls: FileOperationCalls {
        let crossSources = ([source] + extraCrossSources).map { FileDropPlanner.physicalSystemAliasURL(URL(exactPath: $0)).path }
        let crossTargets = ([target] + extraCrossTargets).map { FileDropPlanner.physicalSystemAliasURL(URL(exactPath: $0)).path }
        let trashDir = trash, useIsolatedTrash = useIsolatedTrash, exchangeMode = exchangeMode
        let flushLog = flushLog, removeLog = removeLog, trashLog = trashLog
        let swapHook = swapHook, renameExclusivelyHook = renameExclusivelyHook, renameHook = renameHook
        let removeHook = removeHook, flushHook = flushHook, trashHook = trashHook
        let isCross: @Sendable (Int32, String, Int32, String) -> Bool = { f1, n1, f2, n2 in
            let p1 = Self.resolved(f1, n1), p2 = Self.resolved(f2, n2)
            let p1Src = crossSources.contains { Self.isUnder(p1, $0) }
            let p2Dst = crossTargets.contains { Self.isUnder(p2, $0) }
            let p1Dst = crossTargets.contains { Self.isUnder(p1, $0) }
            let p2Src = crossSources.contains { Self.isUnder(p2, $0) }
            return (p1Src && p2Dst) || (p1Dst && p2Src)
        }
        return FileOperationCalls(
            swap: { a, b in
                if let code = swapHook?(a, b) { return code }
                if isCross(AT_FDCWD, a.path, AT_FDCWD, b.path) { return EXDEV }
                if exchangeMode != .atomic,
                   a.path.contains("/.range-commander-recovery-") || b.path.contains("/.range-commander-recovery-") {
                    return ENOTSUP
                }
                return FileOperationEngine.swap(a, b)
            },
            renameExclusively: { f1, n1, f2, n2 in
                if let code = renameExclusivelyHook?(f1, n1, f2, n2) { return code }
                if isCross(f1, n1, f2, n2) { return EXDEV }
                if exchangeMode == .fat { return ENOTSUP }
                return renameatx_np(f1, n1, f2, n2, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            },
            rename: { f1, n1, f2, n2 in
                if let code = renameHook?(f1, n1, f2, n2) { return code }
                if isCross(f1, n1, f2, n2) { return EXDEV }
                return renameatx_np(f1, n1, f2, n2, 0) == 0 ? 0 : errno
            },
            clone: { _, _, _ in XCTFail("A move never clones"); return ENOTSUP },
            trash: { item in
                guard useIsolatedTrash else {
                    XCTFail("The Trash must not be used")
                    throw Injected()
                }
                let step = trashLog.add(item.lastPathComponent, item.path)
                try trashHook?(step, item)
                let destination = URL(exactPath: trashDir + "/" + item.lastPathComponent)
                try FileManager.default.moveItem(at: item, to: destination)
                return destination
            },
            remove: { folder, name, flags in
                let step = removeLog.add("\(name) \(flags)", name)
                if let code = removeHook?(step, folder, name, flags) { return code }
                return unlinkat(folder, name, flags) == 0 ? 0 : errno
            },
            flush: { descriptor, isFull in
                flushLog.add(isFull ? "full" : "fsync", "")
                if let code = flushHook?(descriptor, isFull) { return code }
                return (isFull ? fcntl(descriptor, F_FULLFSYNC) : fsync(descriptor)) == -1 ? errno : 0
            }
        )
    }

    func move(_ sources: [URL], to targetURL: URL? = nil,
              expectedSourceIdentities: [FileObjectIdentity]? = nil,
              expectedTargetIdentity: FileObjectIdentity? = nil,
              resolveConflict: CopyConflictResolver? = nil,
              progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }) async throws {
        results = []
        let operations = SafeFileOperations(history: history, copyFault: fault, calls: calls)
        let destination = targetURL ?? url("target")
        if let expectedSourceIdentities, let expectedTargetIdentity {
            if let resolveConflict {
                results = try await operations.moveAsync(sources, to: destination,
                                                         expectedSourceIdentities: expectedSourceIdentities,
                                                         expectedTargetIdentity: expectedTargetIdentity,
                                                         progress: progress, resolveConflict: resolveConflict)
            } else {
                try await operations.moveAsync(sources, to: destination,
                                               expectedSourceIdentities: expectedSourceIdentities,
                                               expectedTargetIdentity: expectedTargetIdentity,
                                               progress: progress)
            }
        } else if let resolveConflict {
            results = try await operations.moveAsync(sources, to: destination, progress: progress, resolveConflict: resolveConflict)
        } else {
            try await operations.moveAsync(sources, to: destination, progress: progress)
        }
    }

    func error(_ body: () async throws -> Void) async -> Error? {
        do { try await body(); return nil } catch { return error }
    }

    func restoreLastUndo() {
        guard let item = lastUndo else {
            XCTFail("No taken undo item to restore")
            return
        }
        history.restoreUndo(item)
    }

    func runUndo() async throws -> (error: Error?, progress: UndoProgress, reports: [(Int, Int)]) {
        let item = try history.takeUndo()
        lastUndo = item
        let reports = UndoReportLog()
        let progress = UndoProgress(paths: item.paths, total: item.total) { completed, total in
            reports.add(completed, total)
        }
        let worker = Task.detached { () -> Error? in
            do {
                try Task.checkCancellation()
                try item.action(progress)
                return nil
            } catch {
                return error
            }
        }
        let error = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        return (error, progress, reports.values)
    }

    func undoDirectly(
        _ item: MovedFileOperationItem,
        beforeWrite: @escaping @Sendable () throws -> Void = {},
        onCleanDiscard: @escaping @Sendable () -> Void = {}
    ) async -> Error? {
        let calls = self.calls
        let fault = self.fault
        let worker = Task.detached { () -> Error? in
            do {
                var batch = MoveBatch()
                let prepared = try FileOperationEngine.prepareVolumeUndoItem(item, in: &batch)
                try FileOperationEngine.undoVolumeMove(
                    item, prepared: prepared, calls: calls, fault: fault,
                    beforeWrite: beforeWrite, onCleanDiscard: onCleanDiscard)
                return nil
            } catch {
                return error
            }
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    func makeOperations() -> SafeFileOperations {
        SafeFileOperations(history: history, copyFault: fault, calls: calls)
    }
}

@MainActor
private final class VolumeMoveModelRunner: FileOperationRunning {
    let supportsLocalTransferPause: Bool
    private let operations: SafeFileOperations
    private let afterMoveSucceeded: (() -> Void)?
    /// Runs once, after the first copy or folder copy has returned without an error.
    private var afterCopySucceeded: (() -> Void)?

    init(
        operations: SafeFileOperations,
        supportsLocalTransferPause: Bool = true,
        afterMoveSucceeded: (() -> Void)? = nil,
        afterCopySucceeded: (() -> Void)? = nil
    ) {
        self.operations = operations
        self.supportsLocalTransferPause = supportsLocalTransferPause
        self.afterMoveSucceeded = afterMoveSucceeded
        self.afterCopySucceeded = afterCopySucceeded
    }

    private func copySucceeded() {
        let hook = afterCopySucceeded
        afterCopySucceeded = nil
        hook?()
    }

    @discardableResult
    func copyAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        expectedSourceIdentities: [FileObjectIdentity],
        expectedTargetIdentity: FileObjectIdentity,
        progress: @Sendable @escaping (FileOperationProgress) -> Void,
        resolveConflict: @escaping CopyConflictResolver
    ) async throws -> [CopyItemResult] {
        let results = try await operations.copyAsync(
            sources, to: targetDirectory,
            expectedSourceIdentities: expectedSourceIdentities,
            expectedTargetIdentity: expectedTargetIdentity,
            progress: progress, resolveConflict: resolveConflict)
        copySucceeded()
        return results
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws {
        try await operations.copyBatchAsync(plan, progress: progress, resolveConflict: resolveConflict)
        copySucceeded()
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        XCTFail("Unexpected copyBatchAsync without conflict resolver on VolumeMoveModelRunner")
        throw Injected()
    }

    func copyAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws -> [CopyItemResult] {
        XCTFail("Unexpected copyAsync call on VolumeMoveModelRunner")
        throw Injected()
    }

    func moveAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws {
        XCTFail("Unexpected moveAsync without conflict resolver on VolumeMoveModelRunner")
        throw Injected()
    }

    @discardableResult
    func moveAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void,
        resolveConflict: @escaping CopyConflictResolver
    ) async throws -> [CopyItemResult] {
        let results = try await operations.moveAsync(
            sources, to: targetDirectory, progress: progress, resolveConflict: resolveConflict)
        afterMoveSucceeded?()
        return results
    }

    @discardableResult
    func moveAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        expectedSourceIdentities: [FileObjectIdentity],
        expectedTargetIdentity: FileObjectIdentity,
        progress: @Sendable @escaping (FileOperationProgress) -> Void,
        resolveConflict: @escaping CopyConflictResolver
    ) async throws -> [CopyItemResult] {
        let results = try await operations.moveAsync(
            sources, to: targetDirectory,
            expectedSourceIdentities: expectedSourceIdentities,
            expectedTargetIdentity: expectedTargetIdentity,
            progress: progress, resolveConflict: resolveConflict)
        afterMoveSucceeded?()
        return results
    }
}

private final class UndoReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(Int, Int)] = []
    var values: [(Int, Int)] { lock.withLock { entries } }
    func add(_ completed: Int, _ total: Int) { lock.withLock { entries.append((completed, total)) } }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T?
    var value: T? { lock.withLock { storage } }
    func set(_ value: T) { lock.withLock { storage = value } }
}

final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(step: String, name: String)] = []
    var steps: [String] { lock.withLock { entries.map(\.step) } }
    var names: [String] { lock.withLock { entries.map(\.name) } }
    /// Returns the number of the step, from 1.
    @discardableResult func add(_ step: String, _ name: String) -> Int {
        lock.withLock {
            entries.append((step, name))
            return entries.count
        }
    }
}

private final class ReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [FileOperationProgress] = []
    var values: [FileOperationProgress] { lock.withLock { reports } }
    func add(_ report: FileOperationProgress) { lock.withLock { reports.append(report) } }
}

private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var state: [String: String] = [:]
    var value: [String: String] { lock.withLock { state } }
    func set(_ value: [String: String]) { lock.withLock { state = value } }
}

private final class NameBox: @unchecked Sendable { var value: String? }

private final class AttributeLog {
    private(set) var lines: [String] = []
    func add(_ what: Int32, _ stage: Int32, _ name: String?, _ code: Int32) {
        lines.append("\(what) \(stage) \(name ?? "nil") \(stage == COPYFILE_ERR ? code : 0)")
    }
}

/// `copied` is everything that a copy on APFS or HFS+ has to keep, and `contents` what it has to keep
/// on any volume. `removal` leaves out what removing the items of a folder, or a hard link, changes.
enum TreeDetail { case contents, copied, removal, exact }

/// Every item at and below a path, by the exact bytes of its name, even "._" files. The root is "".
/// HFS+, exFAT and FAT list decomposed names, so names from other volumes have to be decomposed too.
/// Use `finderInfo` and `accessLists` only with a source, to get the expected state of its copy. Each
/// value replaces only that one of exactly this item, which must be in the tree.
func treeState(_ root: String, _ detail: TreeDetail = .exact, skipsAttributeFiles: Bool = false,
               decomposesNames: Bool = false, finderInfo: [String: Data] = [:],
               accessLists: [String: String] = [:]) throws -> [String: String] {
    var result: [String: String] = [:]
    func visit(_ path: String, _ key: String) throws {
        let info = try status(path), kind = info.st_mode & S_IFMT
        var values: [String]
        switch kind {
        case S_IFDIR: values = ["folder"]
        case S_IFLNK: values = ["link \(escaped(try FileManager.default.destinationOfSymbolicLink(atPath: path)))"]
        case S_IFREG:
            let data = try? Data(contentsOf: URL(exactPath: path))
            values = ["file \(info.st_size) \(data.map { "\(SHA256.hash(data: $0))" } ?? "unreadable")"]
        default: values = ["kind \(kind)"]
        }
        var found = attributes(path)
        if let value = finderInfo[key] { found["com.apple.FinderInfo"] = value }
        for (name, value) in found.sorted(by: { $0.key < $1.key })
        where detail == .exact || detail == .removal || !["com.apple.macl", "com.apple.provenance"].contains(name) {
            values.append("\(name)=\(value.count) \(value.count > 64 ? "\(SHA256.hash(data: value))" : value.base64EncodedString())")
        }
        if detail != .contents {
            values.append("mode \(String(info.st_mode, radix: 8)) ACL \(accessLists[key] ?? accessList(path))")
            let isStable = detail != .removal || kind != S_IFDIR
            if isStable { values.append("modified \(info.st_mtimespec.tv_sec)") }
            values.append("flags \(info.st_flags & (detail == .copied ? UInt32(UF_HIDDEN | UF_NODUMP) : .max))")
            if detail != .copied {
                values.append("owner \(info.st_uid) \(info.st_gid) \(FileObjectIdentity(info))")
                if detail == .exact {
                    values.append("links \(info.st_nlink) \(info.st_mtimespec.tv_nsec) changed \(info.st_ctimespec)")
                }
            }
        }
        result[key] = values.joined(separator: ", ")
        guard kind == S_IFDIR else { return }
        guard let names = try? listedNames(atPath: path) else { return result[key]! += ", unreadable" }
        for name in names where !skipsAttributeFiles || !name.utf8.starts(with: "._".utf8) {
            let listed = decomposesNames ? name.decomposedStringWithCanonicalMapping : name
            try visit(path + "/" + name, (key.isEmpty ? "" : key + "/") + escaped(listed))
        }
    }
    try visit(root, "")
    for key in Set(finderInfo.keys).union(accessLists.keys) where result[key] == nil {
        XCTFail("\(root) does not contain \(key)")
    }
    return result
}

/// The real type of a volume, without the code under test
func volumeType(_ path: String) throws -> String {
    var volume = statfs()
    guard statfs(path, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

/// Every open file of this process that leads to exactly this item, or -1 if the item is missing
private func openDescriptors(of name: String, in folder: Int32) -> [Int32] {
    var item = stat()
    guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { return [-1] }
    return (0..<getdtablesize()).filter { descriptor in
        var opened = stat()
        return fstat(descriptor, &opened) == 0 && opened.st_dev == item.st_dev && opened.st_ino == item.st_ino
    }
}

/// Two Unicode forms of a name are equal as strings, so other characters are written as numbers.
private func escaped(_ name: String) -> String {
    name.unicodeScalars.map { $0.isASCII ? String($0) : "{\(String($0.value, radix: 16))}" }.joined()
}

private let exactNames = ["příliš".precomposedStringWithCanonicalMapping, "žluťoučký".decomposedStringWithCanonicalMapping,
                          "é".precomposedStringWithCanonicalMapping + "é".decomposedStringWithCanonicalMapping, "\u{301}combining"]

private let quarantine = "0083;6b0e4c2e;Range Commander Test;11111111-2222-3333-4444-555555555555"

private let appleDouble = "\u{0}\u{5}\u{16}\u{7}"

/// A new file with exactly this name. `mayExist` keeps an existing one.
private func put(_ path: String, _ text: String, mayExist: Bool = false, replacing: Bool = false) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | (replacing ? O_TRUNC : O_EXCL), 0o644)
    guard descriptor >= 0 else {
        if mayExist, errno == EEXIST { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    XCTAssertEqual(write(descriptor, text, text.utf8.count), text.utf8.count, path)
    close(descriptor)
}

private func append(_ text: String, to path: String) throws {
    let descriptor = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW)
    XCTAssertEqual(write(descriptor, text, text.utf8.count), text.utf8.count, path)
    close(descriptor)
}

/// Only the time of the last change shows this.
private func overwriteKeepingTime(_ path: String) throws {
    let info = try status(path), descriptor = open(path, O_WRONLY | O_NOFOLLOW)
    XCTAssertEqual(pwrite(descriptor, "F", 1, 0), 1, path)
    XCTAssertEqual(futimens(descriptor, [info.st_atimespec, info.st_mtimespec]), 0, path)
    close(descriptor)
    let changed = try status(path)
    XCTAssertEqual(changed.st_mtimespec.tv_nsec, info.st_mtimespec.tv_nsec)
    XCTAssertEqual(changed.st_size, info.st_size)
}

private func status(_ path: String) throws -> stat {
    var info = stat()
    guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

private func attributes(_ path: String) -> [String: Data] {
    var names = [CChar](repeating: 0, count: 4_096), result: [String: Data] = [:]
    let length = listxattr(path, &names, names.count, XATTR_NOFOLLOW)
    for name in names.prefix(max(length, 0)).split(separator: 0).map({ String(cString: Array($0) + [0]) }) {
        var value = Data(count: max(getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW), 0))
        let count = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        result[name] = count == value.count ? value : Data("unreadable".utf8)
    }
    return result
}

private func accessList(_ path: String) -> String {
    guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return "none" }
    defer { acl_free(UnsafeMutableRawPointer(list)) }
    guard let text = acl_to_text(list, nil) else { return "unreadable" }
    defer { acl_free(text) }
    let entries = String(cString: text).split(separator: "\n").dropFirst()
    return entries.isEmpty ? "none" : entries.joined(separator: " ")
}

private func path(of descriptor: Int32) -> String {
    var path = [CChar](repeating: 0, count: Int(PATH_MAX))
    XCTAssertEqual(fcntl(descriptor, F_GETPATH, &path), 0)
    return path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
}

func thrown(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

/// In this order: "empty", "file", "link" and "sub/child", each one before its folder
private func makeSmallTree(at path: String) throws {
    for folder in [path, path + "/sub"] { XCTAssertEqual(mkdir(folder, 0o755), 0, "\(folder): \(errno)") }
    try put(path + "/empty", "")
    try put(path + "/file", "contents")
    XCTAssertEqual(setxattr(path + "/file", "com.example.rc", "value", 5, 0, 0), 0)
    XCTAssertEqual(symlink("sub", path + "/link"), 0)
    try put(path + "/sub/child", "child")
}

private func makeFlushTree(at path: String, hasFile: Bool) throws {
    for folder in ["", "/a", "/a/b", "/c"] { XCTAssertEqual(mkdir(path + folder, 0o755), 0) }
    if hasFile { try put(path + "/a/b/file", "contents") }
}

/// A folder with every kind of item that can move. exFAT and FAT have no hard links, no "._" names
/// and no permissions. exFAT cannot remove a name that mixes both Unicode forms.
func makeMovableTree(at path: String, isFAT: Bool = false) throws {
    let composed = "Složka".precomposedStringWithCanonicalMapping
    for folder in ["", "/" + composed, "/empty folder", "/" + composed + "/" + "úroveň".decomposedStringWithCanonicalMapping] {
        XCTAssertEqual(mkdir(path + folder, 0o755), 0, "\(folder): \(errno)")
    }
    try put(path + "/file", "contents")
    XCTAssertEqual(setxattr(path + "/file", "com.example.rc", "value", 5, 0, 0), 0)
    let fork = [UInt8](repeating: 0x52, count: 3_000)
    XCTAssertEqual(setxattr(path + "/file", XATTR_RESOURCEFORK_NAME, fork, fork.count, 0, 0), 0)
    // Three empty files, because exFAT and FAT do not keep their inodes.
    for number in 1...3 { try put(path + "/empty \(number)", "") }
    try put(path + "/" + composed + "/data", String(repeating: "data", count: 2_000))
    try put(path + "/" + "příliš".precomposedStringWithCanonicalMapping, "composed")
    try put(path + "/" + "žluťoučký".decomposedStringWithCanonicalMapping, "decomposed")
    try put(path + "/marked", "marked")
    XCTAssertEqual(setxattr(path + "/marked", "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0), 0)
    XCTAssertEqual(symlink("missing/ž", path + "/broken link"), 0)
    XCTAssertEqual(symlink("file", path + "/link"), 0)
    if !isFAT {
        setACL("allow:read", at: URL(exactPath: path + "/file"))
        XCTAssertEqual(chmod(path + "/marked", 0o444), 0)
        XCTAssertEqual(chflags(path + "/empty 1", UInt32(UF_HIDDEN)), 0)
        try put(path + "/hard 1", "hard link")
        XCTAssertEqual(link(path + "/hard 1", path + "/hard 2"), 0)
    }
    setModified(URL(exactPath: path + "/file"), secondsFromNow: -10_000)
    setModified(URL(exactPath: path + "/" + composed), secondsFromNow: -20_000)
    // Only a real exFAT or FAT volume may refuse this, because it keeps no permissions.
    let code = chmod(path + "/empty folder", 0o555) == 0 ? 0 : errno
    if !["exfat", "msdos"].contains(try volumeType(path)) {
        XCTAssertEqual(code, 0, path)
        XCTAssertEqual(try status(path + "/empty folder").st_mode & 0o7777, 0o555, path)
    }
}

/// Finder info with only the invisible bit. HFS+ adds it to an item with UF_HIDDEN and no Finder info.
let invisibleInfo = Data((0..<32).map { $0 == 8 ? 0x40 : 0 })

/// Lists a tree twice, copies it, and removes the source and then the copy. Nothing may be left.
func verifyMovedTree(from: URL, to: URL, isFAT: Bool = false, isCompressed: Bool, isTracked: Bool,
                     decomposesNames: Bool = false, _ description: String) throws {
    let move = try TreeMove(root: from, from: from, to: to)
    try makeMovableTree(at: move.item, isFAT: isFAT)
    if isCompressed { try makeCompressedFile(move.item + "/compressed") }
    if isTracked { XCTAssertEqual(lchflags(move.item + "/file", UInt32(UF_TRACKED)), 0, "\(description): \(errno)") }
    func state(_ path: String, finderInfo: [String: Data] = [:]) throws -> [String: String] {
        try treeState(path, isFAT ? .contents : .copied, skipsAttributeFiles: isFAT, decomposesNames: decomposesNames,
                      finderInfo: finderInfo)
    }
    let before = try state(move.item)
    if isFAT { XCTAssertLessThanOrEqual(before.count, 20, description) }
    var expected = before
    if try volumeType(to.path) == "hfs", try volumeType(from.path) != "hfs" {
        let hidden = move.item + "/empty 1"
        XCTAssertNotEqual(try status(hidden).st_flags & UInt32(UF_HIDDEN), 0, description)
        XCTAssertNil(attributes(hidden)["com.apple.FinderInfo"], description)
        expected = try state(move.item, finderInfo: ["empty 1": invisibleInfo])
        XCTAssertEqual(Set(before.keys).union(expected.keys).filter { before[$0] != expected[$0] }, ["empty 1"], description)
    }

    let source = try move.list(), again = try move.list()
    for tree in [source, again] { try tree.requireUnchanged(requiresRemoval: true) }
    let copy = try move.copy(source)
    for tree in [source, again, copy] { try tree.requireUnchanged(requiresRemoval: true) }
    XCTAssertEqual(try state(move.item), before, description)
    XCTAssertEqual(try state(move.copy), expected, description)
    XCTAssertEqual(try listedNames(atPath: to.path).filter { !isFAT || !$0.hasPrefix("._") }, ["item"], description)
    guard try state(move.copy) == expected else { return }

    try FileOperationEngine.flush([copy], calls: move.calls)
    for (tree, folder) in [(source, from), (copy, to)] {
        var links: Set<FileObjectIdentity> = []
        try tree.requireUnchanged(requiresRemoval: true)
        try tree.remove(removedLinks: &links, calls: move.calls)
        XCTAssertEqual(try listedNames(atPath: folder.path), [], description)
        if tree === source { XCTAssertEqual(try state(move.copy), expected, description) }
    }
}

/// A copy of an item that a test prepared differs from what it allows.
private struct UnexpectedItem: Error { let path: String, problem: String }

/// Moves the prepared item `name` like `verifyMovedTree`. The expected state of its copy comes from the
/// source before the copy, with only these values replaced. `check` reads both items after the copy. It
/// throws, or returns the Finder info of hidden items that nobody measured, after it has compared it.
/// Nothing is removed after any difference.
func verifyMovedItem(_ name: String, _ move: TreeMove, isFAT: Bool, finderInfo: [String: Data] = [:],
                     accessLists: [String: String] = [:], _ description: String,
                     check: (_ item: String, _ copy: String) throws -> [String: Data] = { _, _ in [:] }) throws {
    let item = move.source.url.path + "/" + name, copied = move.target.url.path + "/" + name
    func state(_ path: String, _ finderInfo: [String: Data] = [:], _ accessLists: [String: String] = [:]) throws -> [String: String] {
        try treeState(path, isFAT ? .contents : .copied, skipsAttributeFiles: isFAT,
                      finderInfo: finderInfo, accessLists: accessLists)
    }
    let before = try state(item)
    var expected = try state(item, finderInfo, accessLists)
    if isFAT { XCTAssertLessThanOrEqual(before.count, 20, description) }

    let source = try move.list(name), copy = try move.copy(source)
    for tree in [source, copy] { try tree.requireUnchanged(requiresRemoval: true) }
    XCTAssertEqual(try state(item), before, description)
    guard try state(item) == before else { return }
    let measured = try check(item, copied)
    // The source is still the same as before the copy.
    if !measured.isEmpty { expected = try state(item, finderInfo.merging(measured) { $1 }, accessLists) }
    let names = try listedNames(atPath: move.target.url.path).filter { !isFAT || !$0.hasPrefix("._") }
    XCTAssertEqual(try state(copied), expected, description)
    XCTAssertEqual(names, [name], description)
    guard try state(copied) == expected, names == [name] else { return }

    try FileOperationEngine.flush([copy], calls: move.calls)
    for (tree, folder) in [(source, move.source.url), (copy, move.target.url)] {
        var links: Set<FileObjectIdentity> = []
        try tree.requireUnchanged(requiresRemoval: true)
        try tree.remove(removedLinks: &links, calls: move.calls)
        XCTAssertEqual(try listedNames(atPath: folder.path), [], description)
        if tree === source { XCTAssertEqual(try state(copied), expected, description) }
    }
}

/// Prints a measured value, and adds it to the file of the parent test if there is one.
func recordMeasured(_ line: String, isPrinted: Bool = true) {
    if isPrinted { print(line) }
    guard let path = ProcessInfo.processInfo.environment["RC_MEASURED_VALUES"] else { return }
    let file = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { return XCTFail("\(path): \(errno)") }
    defer { close(file) }
    let bytes = Array((line + "\n").utf8)
    XCTAssertEqual(write(file, bytes, bytes.count), bytes.count, path)
}

/// Items with UF_HIDDEN, the same as a bit of the Finder info, and other Finder info. exFAT and FAT
/// do not turn the bit into the flag, so `copyfile` loses it and the move from there must be refused.
/// The known results are from probe C (12-probe-c-images).
func verifyMovedFinderInfo(from: URL, to: URL, isFAT: Bool, _ description: String, requireNoFailure: () throws -> Void) throws {
    typealias Marked = (name: String, kind: mode_t, info: Data?, isHidden: Bool)
    func info(_ bytes: [Int: UInt8]) -> Data { Data((0..<32).map { bytes[$0] ?? 0 }) }
    // A type, a creator and a label
    let color: [Int: UInt8] = [0: 0x54, 1: 0x45, 2: 0x58, 3: 0x54, 4: 0x74, 5: 0x74, 6: 0x78, 7: 0x74, 9: 0x0c]
    let bits: [Marked] = [("bit", S_IFREG, invisibleInfo, false), ("bit and color", S_IFREG, info(color.merging([8: 0x40]) { $1 }), false)]
    let others: [Marked] = [("hidden file", S_IFREG, nil, true), ("hidden folder", S_IFDIR, nil, true), ("hidden link", S_IFLNK, nil, true),
                            ("color", S_IFREG, info(color), false), ("icon", S_IFDIR, info([8: 0x04]), false),
                            ("hidden color", S_IFREG, info(color), true)]
    let unmeasured = ["bit and color", "hidden color"]
    let move = try TreeMove(root: from, from: from, to: to)
    let fromType = try volumeType(from.path), toType = try volumeType(to.path)
    let isFromFAT = ["exfat", "msdos"].contains(fromType), keepsFlags = ["apfs", "hfs"].contains(toType)

    func finderInfo(_ path: String) -> Data? { attributes(path)["com.apple.FinderInfo"] }
    func isHidden(_ path: String) throws -> Bool { try status(path).st_flags & UInt32(UF_HIDDEN) != 0 }
    func hasBit(_ info: Data?) -> Bool { info.map { $0.count == 32 && [UInt8]($0)[8] & 0x40 != 0 } ?? false }
    func withoutBit(_ info: Data?) -> [UInt8] {
        var bytes = info.map { [UInt8]($0) } ?? [UInt8](repeating: 0, count: 32)
        if bytes.count == 32 { bytes[8] &= ~0x40 }
        return bytes
    }
    func describe(_ path: String) throws -> String {
        "info \(finderInfo(path).map { $0.map { String(format: "%02x", $0) }.joined() } ?? "none"), hidden \(try isHidden(path))"
    }
    /// Sets the Finder info before the flag, because the system can change the flag with it.
    func create(_ item: Marked, in folder: String) throws {
        let path = folder + "/" + item.name
        switch item.kind {
        case S_IFDIR: XCTAssertEqual(mkdir(path, 0o755), 0, path)
        case S_IFLNK: XCTAssertEqual(symlink("missing", path), 0, path)
        default: try put(path, "contents")
        }
        if let info = item.info {
            let code = info.withUnsafeBytes {
                setxattr(path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            } == 0 ? 0 : errno
            guard code == 0 else { throw UnexpectedItem(path: path, problem: "setxattr \(code)") }
        }
        if item.isHidden, lchflags(path, UInt32(UF_HIDDEN)) != 0 { throw UnexpectedItem(path: path, problem: "lchflags \(errno)") }
        // Only HFS+ may add the bit itself, so its real state is used.
        let found = finderInfo(path), hidden = try isHidden(path)
        let isHiddenOrBit = item.isHidden || hasBit(item.info)
        let isCorrect = fromType == "hfs" && isHiddenOrBit
            ? (found == nil || found?.count == 32) && withoutBit(found) == withoutBit(item.info)
                && (item.isHidden ? hidden : (hasBit(found) || hidden))
            : found == item.info && hidden == (item.isHidden || (hasBit(item.info) && !isFromFAT))
        if fromType == "hfs" { recordMeasured("VOLUMEMOVE \(description), source \(item.name): \(try describe(path))") }
        guard isCorrect else { throw UnexpectedItem(path: path, problem: "source \(try describe(path))") }
    }

    let items = others + (isFromFAT ? [] : bits)
    XCTAssertEqual(mkdir(move.item, 0o755), 0, description)
    for item in items { try create(item, in: move.item) }
    var added: [String: Data] = [:]
    if toType == "hfs", fromType != "hfs" {
        for item in items where item.isHidden && item.info == nil { added[item.name] = invisibleInfo }
    }
    try verifyMovedItem("item", move, isFAT: isFAT, finderInfo: added, description) { source, copy in
        var found: [String: Data] = [:]
        for item in items {
            let paths = [source, copy].map { $0 + "/" + item.name }, hidden = try paths.map(isHidden)
            let problem = "source \(try describe(paths[0])), copy \(try describe(paths[1]))"
            guard unmeasured.contains(item.name) else {
                guard hidden[0] == hidden[1] else { throw UnexpectedItem(path: paths[1], problem: problem) }
                continue
            }
            recordMeasured("VOLUMEMOVE \(description), \(item.name): \(problem)")
            let infos = paths.map(finderInfo)
            guard !keepsFlags || hidden[0] == hidden[1], let copied = infos[1], infos[0]?.count == 32, copied.count == 32,
                  withoutBit(infos[0]) == withoutBit(copied),
                  hasBit(infos[0]) || hidden[0], hasBit(copied) || hidden[1] else {
                throw UnexpectedItem(path: paths[1], problem: problem)
            }
            found[item.name] = copied
        }
        return found
    }

    for item in isFromFAT ? bits : [] {
        try requireNoFailure()
        let name = "refused " + item.name, folder = from.path + "/" + name, path = folder + "/" + item.name
        let description = "\(description), \(name)"
        XCTAssertEqual(mkdir(folder, 0o755), 0, description)
        try create(item, in: folder)
        func state() throws -> [String: String] { try treeState(folder, skipsAttributeFiles: true) }
        let before = try state(), names = try listedNames(atPath: folder), tree = try move.list(name)
        XCTAssertLessThanOrEqual(before.count, 20, description)
        let error = thrown { _ = try move.copy(tree) }
        XCTAssertEqual(text(error),
                       text(FileManagerError.copyFailed(URL(exactPath: path), ENOTSUP)), description)
        let copied = to.path + "/" + name + "/" + item.name
        if (try? status(copied)) != nil { recordMeasured("VOLUMEMOVE \(description): source \(try describe(path)), copy \(try describe(copied))") }
        XCTAssertEqual(try state(), before, description)
        XCTAssertEqual(try listedNames(atPath: folder), names, description)
        try tree.requireUnchanged(requiresRemoval: true)
        XCTAssertTrue(move.discardCopy(), description)
        XCTAssertEqual(try listedNames(atPath: to.path), [], description)
        try requireNoFailure()
        var links: Set<FileObjectIdentity> = []
        try tree.remove(removedLinks: &links, calls: move.calls)
        XCTAssertEqual(try listedNames(atPath: from.path), [], description)
    }
}

/// Both folders give another right to everything below them, and every item has three own entries.
func verifyMovedAccessLists(from: URL, to: URL, _ description: String) throws {
    let move = try TreeMove(root: from, from: from, to: to)
    setACL("allow,file_inherit,directory_inherit:readattr", at: from)
    setACL("allow,file_inherit,directory_inherit:readsecurity", at: to)
    for folder in ["", "/folder"] { XCTAssertEqual(mkdir(move.item + folder, 0o755), 0, description) }
    for file in ["/file", "/folder/nested"] { try put(move.item + file, "contents") }
    for path in ["", "/folder", "/file", "/folder/nested"].map({ move.item + $0 }) {
        addOwnAccess(to: path, description)
        XCTAssertEqual(accessEntries(path).filter(isInherited).count, 1, "\(description): \(accessEntries(path))")
    }
    try verifyMovedItem("item", move, isFAT: false,
                        accessLists: copiedAccessLists(of: move.item, inheriting: "readsecurity"), description)
}

/// A link that is moved itself, and links in a moved folder and in a folder below it
func verifyMovedLinkQuarantines(from: URL, to: URL, isFAT: Bool, _ description: String, requireNoFailure: () throws -> Void) throws {
    let move = try TreeMove(root: from, from: from, to: to), name = "com.apple.quarantine", value = Data(quarantine.utf8)
    for (root, marked) in [("link", [""]), ("item", ["/link", "/folder/link"])] {
        try requireNoFailure()
        let item = from.path + "/" + root
        if root == "item" {
            for folder in ["", "/folder"] { XCTAssertEqual(mkdir(item + folder, 0o755), 0, description) }
            XCTAssertEqual(symlink("missing", item + "/plain"), 0, description)
        }
        for path in marked.map({ item + $0 }) {
            XCTAssertEqual(symlink("missing", path), 0, description)
            let code = value.withUnsafeBytes { setxattr(path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) } == 0 ? 0 : errno
            guard code == 0, attributes(path)[name] == value else {
                throw UnexpectedItem(path: path, problem: "setxattr \(code), \(attributes(path).keys.sorted())")
            }
        }
        try verifyMovedItem(root, move, isFAT: isFAT, "\(description), \(root)") { _, copy in
            for path in marked.map({ copy + $0 }) where attributes(path)[name] != value {
                throw UnexpectedItem(path: path, problem: "another quarantine")
            }
            if root == "item", attributes(copy + "/plain")[name] != nil {
                throw UnexpectedItem(path: copy + "/plain", problem: "a new quarantine")
            }
            return [:]
        }
    }
}

/// The system reads the contents from this attribute: type 3, the size, and 0xff for plain data.
/// With `missing`, so many bytes of the data are missing, but the size is the same.
private func makeCompressedFile(_ path: String, missing: Int = 0) throws {
    let text = Data(String(repeating: "compressed contents ", count: 100).utf8)
    let size = withUnsafeBytes(of: UInt64(text.count).littleEndian) { Data($0) }
    let value = Data("fpmc".utf8) + Data([3, 0, 0, 0]) + size + Data([0xff]) + text.dropLast(missing)
    try put(path, "")
    XCTAssertEqual(value.withUnsafeBytes {
        setxattr(path, "com.apple.decmpfs", $0.baseAddress, $0.count, 0, XATTR_SHOWCOMPRESSION)
    }, 0)
    XCTAssertEqual(chflags(path, UInt32(UF_COMPRESSED)), 0)
    if missing == 0 { XCTAssertEqual(try Data(contentsOf: URL(exactPath: path)), text) }
}

/// The sizes of the attributes with the data of a compressed file, or -1
private func storedSizes(_ path: String) -> [Int] {
    ["com.apple.decmpfs", XATTR_RESOURCEFORK_NAME].map {
        getxattr(path, $0, nil, 0, 0, XATTR_NOFOLLOW | XATTR_SHOWCOMPRESSION)
    }
}

private let everyone = "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:"

/// Nothing in a folder inherits these. They refuse nothing.
private let ownAccess = ["allow:read", "allow:chown", "allow:readextattr"].map { everyone + $0 }

/// The entries of an item in the order in which the system stored them
private func accessEntries(_ path: String) -> [String] {
    guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return [] }
    defer { acl_free(UnsafeMutableRawPointer(list)) }
    guard let text = acl_to_text(list, nil) else { return ["unreadable"] }
    defer { acl_free(text) }
    return String(cString: text).split(separator: "\n").dropFirst().map(String.init)
}

private func isInherited(_ entry: String) -> Bool {
    entry.split(separator: ":", omittingEmptySubsequences: false).dropLast().last?.split(separator: ",").contains("inherited") == true
}

/// Replaces the whole list with exactly these entries.
private func setAccessEntries(_ entries: [String], of path: String) {
    guard let list = acl_from_text((["!#acl 1"] + entries).map { $0 + "\n" }.joined()) else {
        return XCTFail("The access list is not valid: \(errno), \(entries)")
    }
    XCTAssertEqual(acl_set_link_np(path, ACL_TYPE_EXTENDED, list), 0, "\(path): \(errno)")
    acl_free(UnsafeMutableRawPointer(list))
}

/// Puts own entries before the inherited ones. The system could store them in another order.
func addOwnAccess(to path: String, _ description: String) {
    let inherited = accessEntries(path)
    XCTAssertTrue(inherited.allSatisfy(isInherited), "\(description): \(inherited)")
    setAccessEntries(ownAccess + inherited, of: path)
    let own = accessEntries(path).filter { !isInherited($0) }
    XCTAssertEqual(own.sorted(), ownAccess.sorted(), "\(description): \(path)")
    XCTAssertEqual(accessEntries(path).filter(isInherited), inherited, "\(description): \(path)")
    recordMeasured("VOLUMEMOVE own entries were stored as \(own): \(description)", isPrinted: own != ownAccess)
}

/// The access lists of a complete copy for `treeState`: first the own entries of the source, as the
/// system stored them, and then the right that a target folder gives to all items below it.
func copiedAccessLists(of item: String, inheriting right: String?) throws -> [String: String] {
    var result: [String: String] = [:]
    for key in try treeState(item, .contents).keys {
        let path = item + (key.isEmpty ? "" : "/" + key)
        let flags = (try status(path).st_mode & S_IFMT) == S_IFDIR ? ",file_inherit,directory_inherit" : ""
        let entries = accessEntries(path).filter { !isInherited($0) }
            + (right.map { [everyone + "allow,inherited\(flags):" + $0] } ?? [])
        result[key] = entries.isEmpty ? "none" : entries.joined(separator: " ")
    }
    return result
}

/// Sets one entry for everyone, or removes the whole list.
private func setACL(_ entry: String?, at url: URL) {
    let everyone = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:"
    guard let acl = entry.map({ acl_from_text(everyone + $0 + "\n") }) ?? acl_init(1) else {
        return XCTFail("The access list is not valid: \(errno)")
    }
    XCTAssertEqual(acl_set_file(url.path, ACL_TYPE_EXTENDED, acl), 0, "\(errno)")
    acl_free(UnsafeMutableRawPointer(acl))
}
