import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Clones and sparse copies. Uses only its own files, and every copy its own Trash, see `CloneFixture`.
@MainActor
final class CloneCopyTests: XCTestCase {
    // MARK: Results that fail without clones or sparse copies

    func testFileIsCloned() async throws { try await verifyCloned(.file) }
    func testFolderIsCloned() async throws { try await verifyCloned(.folder) }
    func testReplacementIsCloned() async throws { try await verifyCloned(.replace) }

    private func verifyCloned(_ place: Place) async throws {
        for unsupported in [nil, ENOTSUP, EXDEV] as [Int32?] {
            let f = try fixture(place), history = OperationHistory(), before = describe(f.file), original = describe(f.item)
            let failure = await f.copy(clone: { unsupported ?? $2() }, history: history)
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            let copy = f.output
            if unsupported == nil {
                XCTAssertEqual(cloneID(copy), cloneID(f.file), "\(place): not a clone")
            } else {
                XCTAssertNotEqual(cloneID(copy), cloneID(f.file), "\(place): the copy must be an ordinary one")
            }
            XCTAssertNotEqual(cloneID(copy), 0)
            XCTAssertEqual(try Data(contentsOf: copy), f.contents)
            XCTAssertEqual(try listedNames(atPath: f.target.path), ["item"])

            // Undo, and the original of a replacement.
            XCTAssertNoThrow(try history.undo())
            XCTAssertEqual(describe(f.item), original)
            XCTAssertEqual(try listedNames(atPath: f.trash.path), [])
            XCTAssertEqual(describe(f.file), before)

            // Neither file changes the other one.
            let again = await f.copy(clone: { unsupported ?? $2() })
            XCTAssertNil(again, again?.localizedDescription ?? "")
            try overwrite(copy, at: 5_000, with: "copy")
            XCTAssertEqual(describe(f.file), before)
            let changed = describe(copy)
            try overwrite(f.file, at: 100, with: "source")
            XCTAssertEqual(describe(copy), changed)
            XCTAssertNotEqual(describe(f.file), before)
        }
    }

    func testOrdinaryCopyKeepsHoles() async throws {
        for (name, holes, extra) in sparseLayouts {
            let f = try fixture()
            try makeSparseFile(f.file, holes: holes, extra: extra)
            let log = ProgressLog()
            let failure = await f.copy(clone: { _, _, _ in EXDEV }, progress: log.append)
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            try assertSparseCopy(f.output, of: f.file, name)
            log.assertComplete(Int64(4 * mebibyte + extra), name)
        }
    }

    func testComparisonCopyKeepsHoles() async throws { try await verifyFolderCopy(isMirror: false) }
    func testMirrorKeepsHoles() async throws { try await verifyFolderCopy(isMirror: true) }

    private func verifyFolderCopy(isMirror: Bool) async throws {
        for (name, holes, extra) in sparseLayouts {
            let f = try fixture()
            try makeSparseFile(f.file, holes: holes, extra: extra)
            let (plan, store) = try await folderCopy(f, isMirror: isMirror)
            let log = ProgressLog()
            let receipt = try await FolderCopyReceipt.execute(plan, progress: log.append, resolveConflict: nil,
                                                              mirrorJournalStore: store)
            try assertSparseCopy(f.output, of: f.file, name)
            let bytes = log.values.compactMap(\.completedBytes)
            XCTAssertEqual(bytes, bytes.sorted(), name)
            XCTAssertEqual(bytes.max(), Int64(4 * mebibyte + extra), name)
            try receipt.undo()
            XCTAssertNil(describe(f.output))
        }
    }

    private func folderCopy(_ f: CloneFixture, isMirror: Bool) async throws -> (FolderCopyPlan, FolderMirrorJournalStore) {
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: f.source, rightTabID: UUID(), rightRoot: f.target,
                                                includeHiddenEntries: true, compareFileContents: true)
        let result = try await FolderComparisonService().compare(snapshot)
        let plan = isMirror ? try FolderCopyService().makeMirrorPlan(from: result, direction: .leftToRight)
            : try FolderCopyService().makeUpdatePlan(from: result, direction: .leftToRight)
        // Nothing is replaced, so nothing can reach the Trash.
        guard plan.files.count == 1, plan.files[0].destinationFingerprint == nil else { throw POSIXError(.EEXIST) }
        return (plan, try FolderMirrorJournalStore(directory: f.root.appendingPathComponent("journal")))
    }

    private let mebibyte = 1_024 * 1_024
    private var sparseLayouts: [(String, [(Int, Int)], Int)] {
        [("start", [(0, 3 * mebibyte)], 0), ("middle", [(mebibyte, 2 * mebibyte)], 1_234),
         ("end", [(mebibyte, 3 * mebibyte)], 0), ("several", [(0, mebibyte), (2 * mebibyte, mebibyte)], 0),
         ("only holes", [(0, 4 * mebibyte)], 0)]
    }

    private func assertSparseCopy(_ copy: URL, of source: URL, _ name: String) throws {
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: source), name)
        // The source has holes of at least 2 MB, and an ordinary copy has none.
        let blocks = try allocatedBytes(source)
        XCTAssertLessThanOrEqual(blocks, 3 * mebibyte, name)
        XCTAssertLessThanOrEqual(try allocatedBytes(copy), blocks + 256 * 1_024, "\(name): the holes were filled")
    }

    // MARK: Conditions

    func testOnlySuitableFilesAreCloned() async throws {
        func acl(_ entry: String, _ url: URL) throws { try runTool("/bin/chmod", ["+a", entry, url.path]) }
        func flags(_ flags: Int32, _ url: URL) throws {
            XCTAssertEqual(chflags(url.path, UInt32(flags)), 0)
            XCTAssertEqual(try status(url).st_flags & UInt32(flags), UInt32(flags))
        }
        let cases: [(name: String, isCloned: Bool, prepare: (CloneFixture) throws -> Void)] = [
            ("plain", true, { _ in }),
            ("mode 0400", true, { XCTAssertEqual(chmod($0.file.path, 0o400), 0) }),
            ("hidden", true, { try flags(UF_HIDDEN, $0.file) }),
            ("nodump", true, { try flags(UF_NODUMP, $0.file) }),
            ("compressed", true, { f in
                // The system reads the contents from this attribute: type 3, the size, and 0xff for plain data.
                let text = Data(String(repeating: "compressed contents ", count: 100).utf8)
                let size = withUnsafeBytes(of: UInt64(text.count).littleEndian) { Data($0) }
                let value = Data("fpmc".utf8) + Data([3, 0, 0, 0]) + size + Data([0xff]) + text
                try Data().write(to: f.file)
                XCTAssertEqual(value.withUnsafeBytes {
                    setxattr(f.file.path, "com.apple.decmpfs", $0.baseAddress, $0.count, 0, XATTR_SHOWCOMPRESSION)
                }, 0)
                // This flag also changes the modification time.
                try flags(UF_COMPRESSED, f.file)
                makeOld(f.file)
                XCTAssertEqual(try Data(contentsOf: f.file), text)
            }),
            ("hard link", true, { XCTAssertEqual(link($0.file.path, $0.root.path + "/link"), 0) }),
            ("folder: deny delete", true, { try acl("everyone deny delete", $0.target) }),
            ("folder: inherited by folders", true, { try acl("everyone allow read,directory_inherit", $0.target) }),
            ("empty", false, { try Data().write(to: $0.file); makeOld($0.file) }),
            ("setuid", false, { XCTAssertEqual(chmod($0.file.path, 0o4755), 0) }),
            ("setgid", false, { XCTAssertEqual(chmod($0.file.path, 0o2755), 0) }),
            ("other group", false, { try useOtherGroup($0.file) }),
            ("locked", false, { try flags(UF_IMMUTABLE, $0.file) }),
            ("append-only", false, { try flags(UF_APPEND, $0.file) }),
            ("opaque", false, { try flags(UF_OPAQUE, $0.file) }),
            ("tracked", false, { try flags(UF_TRACKED, $0.file) }),
            ("access list", false, { try acl("everyone allow read", $0.file) }),
            ("folder: append-only", false, { try flags(UF_APPEND, $0.target) }),
            ("folder: inherited by files", false, { try acl("everyone allow read,file_inherit", $0.target) }),
            ("folder: inherited deny read", false, { try acl("everyone deny read,file_inherit,only_inherit", $0.target) }),
            ("folder: deny delete_child", false, { try acl("everyone deny delete_child", $0.target) })
        ]
        for (name, isCloned, prepare) in cases {
            let f = try fixture()
            try prepare(f)
            let source = try status(f.file), contents = try Data(contentsOf: f.file)
            XCTAssertLessThan(source.st_mtimespec.tv_sec, time(nil) - 60, "\(name): the file is too new to be cloned")
            let failure = await f.copy()
            XCTAssertNil(failure, "\(name): \(failure?.localizedDescription ?? "")")
            XCTAssertEqual(f.clones.urls.count, isCloned ? 1 : 0, name)
            let copy = try status(f.output)
            XCTAssertEqual(copy.st_mode, source.st_mode, name)
            XCTAssertEqual(copy.st_gid, source.st_gid, name)
            // An ordinary copy has never kept this flag.
            XCTAssertEqual(copy.st_flags, name == "tracked" ? 0 : source.st_flags, name)
            XCTAssertEqual(copy.st_nlink, 1, name)
            XCTAssertEqual(cloneID(f.output) == cloneID(f.file), isCloned, name)
            if name != "folder: inherited deny read" { XCTAssertEqual(try Data(contentsOf: f.output), contents, name) }
        }
    }

    /// If it were cloned, these writes would make the copy fail. Nothing here depends on a real writer.
    func testRecentlyChangedFileIsNotCloned() async throws {
        for place in Place.allCases {
            for seconds in [0, 60] {
                let f = try fixture(place), file = f.file, text = FileLog(), description = "\(place) \(seconds)"
                setModified(file, secondsFromNow: seconds)
                let failure = await f.copy(clone: { _, _, real in
                    text.run { try overwrite(file, at: 10, with: "before") }
                    let code = real()
                    text.run { try overwrite(file, at: 10, with: "after") }
                    return code
                })
                XCTAssertNil(failure, "\(description): \(failure?.localizedDescription ?? "")")
                XCTAssertNil(text.error)
                XCTAssertEqual(f.clones.urls, [], description)
                XCTAssertEqual(try Data(contentsOf: f.output), f.contents, description)
                XCTAssertNotEqual(cloneID(f.output), cloneID(file), description)
            }
        }
    }

    /// Only an open file can lose this permission before the check. The ordinary copy reports it.
    func testFileWithoutReadPermissionIsNotCloned() async throws {
        try skipIfRoot()
        let f = try fixture(), file = f.file
        let failure = await f.copy(atCheckpoint: { if $0 == 2 { _ = chmod(file.path, 0) } })
        XCTAssertEqual(f.clones.urls, [])
        assertClean(failure, .copyFailed(file, EACCES))
        XCTAssertNil(describe(f.output))
    }

    func testUnsuitableFolderIsReportedByTheOrdinaryCopy() async throws {
        try skipIfRoot()
        let f = try fixture()
        XCTAssertEqual(chmod(f.target.path, 0o555), 0)
        assertClean(await f.copy(), .writeFailed(f.output, EACCES))
        XCTAssertEqual(chmod(f.target.path, 0o755), 0)
        XCTAssertEqual(chflags(f.target.path, UInt32(UF_IMMUTABLE)), 0)
        assertClean(await f.copy(), .writeFailed(f.output, EPERM))
        XCTAssertEqual(f.clones.urls, [])
        XCTAssertEqual(chflags(f.target.path, 0), 0)

        // A link to the folder is never followed for a clone.
        let link = f.root.appendingPathComponent("link")
        XCTAssertEqual(symlink(f.target.path, link.path), 0)
        let operations = f.operations(f.calls())
        _ = try await operations.copyAsync([f.item(in: f.source)], to: link, progress: { _ in })
        XCTAssertEqual(f.clones.urls, [])
        XCTAssertEqual(try Data(contentsOf: f.output), f.contents)
    }

    func testMarkedCopyIsNeverCloned() async throws {
        let f = try fixture()
        try makeSparseFile(f.file, holes: [(0, 3 * mebibyte)])
        let quarantine = FileQuarantine(value: Data("0083;00000000;RangeCommanderTests;".utf8))
        _ = try await f.operations(f.calls()).copyAsync(
            [f.file], to: f.target, quarantine: quarantine, expectedSourceIdentities: nil,
            expectedTargetIdentity: .capture(at: f.target), progress: { _ in }, resolveConflict: nil)
        XCTAssertEqual(f.clones.urls, [])
        XCTAssertEqual(attributes(f.output)["com.apple.quarantine"], quarantine.value)
        XCTAssertEqual(try Data(contentsOf: f.output), try Data(contentsOf: f.file))
        XCTAssertGreaterThanOrEqual(try allocatedBytes(f.output), 4 * mebibyte)
    }

    // MARK: Failed calls

    func testFailedCloneIsFinal() async throws {
        for place in Place.allCases {
            for code in [EEXIST, ENOSPC, EDQUOT, EFBIG, EIO, EACCES, EPERM, EROFS, ENOENT, ENOTDIR, EINVAL] {
                let f = try fixture(place), original = describe(f.item), history = OperationHistory()
                let failure = await f.copy(clone: { _, _, _ in code }, history: history)
                let hidden = try XCTUnwrap(f.clones.urls.first)
                let expected: FileManagerError = switch code {
                case EEXIST: .destinationExists(hidden)
                case ENOSPC, EDQUOT, EFBIG, EROFS, ENOENT, ENOTDIR: .writeFailed(f.output, code)
                default: .copyFailed(f.file, code)
                }
                assertClean(failure, expected, "\(place) \(code)")
                XCTAssertEqual(f.clones.urls.count, 1)
                XCTAssertEqual(describe(f.item), original, "\(place) \(code)")
                XCTAssertEqual(try listedNames(atPath: f.target.path), original == nil ? [] : ["item"])
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testItemAfterAFailedCloneStaysAndNothingIsCopied() async throws {
        for code in [ENOTSUP, EXDEV, EIO, EEXIST] {
            for foreign in [Foreign.file, .folder, .brokenLink] {
                let f = try fixture(), history = OperationHistory()
                let failure = await f.copy(clone: { _, hidden, _ in
                    f.put(foreign, at: hidden)
                    return code
                }, history: history)
                let hidden = try XCTUnwrap(f.clones.urls.first)
                if code == EEXIST {
                    assertClean(failure, .destinationExists(hidden))
                } else {
                    assertUncertain(failure, .copyFailed(f.file, code), [hidden], "\(foreign) \(code)")
                }
                XCTAssertEqual(describe(hidden), f.foreign.text)
                XCTAssertNil(describe(f.output))
                XCTAssertNil(describe(f.missing))
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    /// The real call must not create the target of a broken link at the hidden name.
    func testBrokenLinkAtTheHiddenNameIsNeverFollowed() async throws {
        let f = try fixture()
        let failure = await f.copy(clone: { _, hidden, real in
            f.put(.brokenLink, at: hidden)
            return real()
        })
        assertClean(failure, .destinationExists(try XCTUnwrap(f.clones.urls.first)))
        XCTAssertNil(describe(f.missing))
        XCTAssertEqual(describe(f.clones.urls[0]), f.foreign.text)
    }

    func testFailedRenameRemovesTheClone() async throws {
        for place in Place.allCases {
            for code in [EIO, EACCES, ENOTSUP] {
                let f = try fixture(place), original = describe(f.item)
                assertClean(await f.copy(rename: { _, _, _ in code }), .writeFailed(f.output, code), "\(place)")
                XCTAssertEqual(describe(f.item), original)
                XCTAssertEqual(try listedNames(atPath: f.target.path), original == nil ? [] : ["item"])
            }
        }
    }

    func testLaterFailureInAFolderRemovesItsClones() async throws {
        let f = try fixture(.folder), once = OnceFlag(), folder = f.file.deletingLastPathComponent()
        for name in ["a", "b", "c"] {
            let file = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            makeOld(file)
        }
        let failure = await f.copy(clone: { _, _, real in f.clones.urls.count < 3 || !once.claim() ? real() : EIO })
        XCTAssertEqual(failure?.disposition, .clean)
        XCTAssertEqual(f.clones.urls.count, 3)
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    // MARK: Items of other apps (point 7 of the Audit)

    func testItemThatReplacedTheHiddenCloneStays() async throws {
        for place in Place.allCases {
            for foreign in [Foreign.file, .changedClone, .link, .folder, .pipe, .hardLink, .nothing] {
                let f = try fixture(place), original = describe(f.item), history = OperationHistory()
                let failure = await f.copy(clone: { _, hidden, real in
                    let code = real()
                    f.put(foreign, at: hidden)
                    return code
                }, history: history)
                let hidden = try XCTUnwrap(f.clones.urls.first)
                let leftover = place == .folder && foreign != .nothing ? [f.item] : []
                assertUncertain(failure, .itemChangedSinceOperation(f.output), [hidden], others: leftover, "\(place) \(foreign)")
                XCTAssertEqual(describe(hidden), f.foreign.text, "\(place) \(foreign)")
                if place != .folder { XCTAssertEqual(describe(f.item), original) }
                if place != .replace { XCTAssertNil(describe(f.output)) }
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testItemAtTheFinalNameIsACollision() async throws {
        for place in Place.allCases {
            for foreign in [Foreign.file, .olderClone, .newerClone, .brokenLink, .folder] {
                let f = try fixture(place), original = describe(f.item), history = OperationHistory()
                let failure = await f.copy(rename: { _, final, real in
                    f.put(foreign, at: final)
                    return real()
                }, history: history)
                let final = try XCTUnwrap(f.foreign.url), description = "\(place) \(foreign)"
                XCTAssertEqual(describe(final), f.foreign.text, description)
                XCTAssertNil(describe(f.clones.urls[0]), description)
                XCTAssertNil(describe(f.missing), description)
                XCTAssertFalse(history.canUndo)
                if place == .file {
                    assertClean(failure, .destinationExists(f.output), description)
                } else {
                    // Our folder has to stay, because the other item is in it.
                    XCTAssertEqual(failure?.message, FileManagerError.destinationExists(f.output).localizedDescription)
                    XCTAssertEqual(failure?.disposition, .partialUncertain, description)
                    XCTAssertEqual(failure?.affectedPaths.map(physicalPath), [(place == .folder ? f.item : final).path])
                }
                if place == .replace { XCTAssertEqual(describe(f.item), original, description) }
            }
        }
    }

    func testItemThatReplacedTheRenamedCloneStays() async throws {
        for place in Place.allCases {
            for isAfterRename in [false, true] {
                for foreign in [Foreign.file, .olderClone, .newerClone, .brokenLink, .folder] {
                    let f = try fixture(place), original = describe(f.item), history = OperationHistory(), final = URLLog()
                    let failure = await f.copy(rename: { hidden, newURL, real in
                        final.append(newURL)
                        if !isAfterRename { f.put(foreign, at: hidden) }
                        let code = real()
                        if isAfterRename { f.put(foreign, at: newURL) }
                        return code
                    }, history: history)
                    let url = try XCTUnwrap(final.urls.first), description = "\(place) \(foreign) \(isAfterRename)"
                    assertUncertain(failure, .itemChangedSinceOperation(f.output), [url],
                                    others: place == .folder ? [f.item] : [], description)
                    XCTAssertEqual(describe(url), f.foreign.text, description)
                    XCTAssertNil(describe(f.clones.urls[0]), description)
                    if place == .replace { XCTAssertEqual(describe(f.item), original, description) }
                    XCTAssertFalse(history.canUndo)
                }
            }
        }
    }

    func testRollbackKeepsAnItemThatReplacedTheRecordedClone() async throws {
        for foreign in [Foreign.file, .olderClone, .newerClone] {
            let f = try fixture(), output = f.output, once = OnceFlag(), history = OperationHistory()
            let failure = await f.copy(history: history, progress: { value in
                guard (value.completedBytes ?? 0) > 0, once.claim() else { return }
                f.put(foreign, at: output)
                withUnsafeCurrentTask { $0?.cancel() }
            })
            XCTAssertEqual(failure?.wasCancellation, true)
            XCTAssertEqual(failure?.disposition, .partialUncertain)
            XCTAssertEqual(failure?.affectedPaths.map(physicalPath), [output.path])
            XCTAssertEqual(describe(output), f.foreign.text)
            XCTAssertFalse(history.canUndo)
        }
    }

    func testFailedRenameOfAReplacedHiddenItemReportsBothPaths() async throws {
        for place in Place.allCases {
            for code in [EIO, EEXIST] {
                let f = try fixture(place), final = URLLog()
                let failure = await f.copy(rename: { hidden, newURL, _ in
                    final.append(newURL)
                    f.put(.file, at: hidden)
                    return code
                })
                let hidden = try XCTUnwrap(f.clones.urls.first)
                assertUncertain(failure, code == EEXIST ? .destinationExists(f.output) : .writeFailed(f.output, code),
                                [hidden] + final.urls, others: place == .folder ? [f.item] : [], "\(place) \(code)")
                XCTAssertEqual(describe(hidden), f.foreign.text)
            }
        }
    }

    /// The text names the final place (#168), and the paths say where the item really is.
    func testUncertainReplacementUnderAnotherNameIsNamedByItsDestination() async throws {
        let f = try fixture(), renamed = f.target.appendingPathComponent("renamed")
        try Data("original".utf8).write(to: renamed)
        let failure = await f.copy(clone: { _, hidden, real in
            let code = real()
            f.put(.file, at: hidden)
            return code
        }, name: "renamed")
        assertUncertain(failure, .itemChangedSinceOperation(renamed), [try XCTUnwrap(f.clones.urls.first)])
        XCTAssertTrue(failure?.message.contains("renamed") == true, failure?.message ?? "no error")
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "original")
    }

    func testUncertainPathStaysMarkedWhenTheRollbackFailsToo() async throws {
        let name = "příliš"
        for form in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping] {
            for first in [nil, Foreign.folder, .nothing] {
                let f = try fixture(.folder), target = f.root.path + "/" + form, folder = f.item(in: f.source).path + "/" + form
                XCTAssertEqual(mkdir(target, 0o755), 0)
                XCTAssertEqual(mkdir(folder, 0o755), 0)
                XCTAssertEqual(rename(f.file.path, folder + "/child"), 0)
                let earlier = f.source.appendingPathComponent("earlier")
                try Data("earlier".utf8).write(to: earlier)
                makeOld(earlier)
                let failure = await f.copy([earlier, f.item(in: f.source)], to: URL(exactPath: target), clone: { _, hidden, real in
                    let code = real()
                    guard f.clones.urls.count == 2 else { return code }
                    if let first { f.put(first, at: URL(exactPath: target + "/earlier")) }
                    f.put(.folder, at: hidden)
                    return code
                })
                let description = failure?.localizedDescription ?? "no error"
                XCTAssertEqual(failure?.disposition, first == nil ? .partialUncertain : .rollbackFailed, description)
                let cause = FileManagerError.itemChangedSinceOperation(f.file).localizedDescription
                XCTAssertEqual(first == nil ? failure?.message : failure?.cause, cause)
                let hidden = try XCTUnwrap(f.clones.urls.last)
                let marked = try XCTUnwrap(failure?.uncertainPaths.first { $0.lastPathComponent == hidden.lastPathComponent })
                XCTAssertTrue(failure?.affectedPaths.contains(marked) == true, description)
                // Every path in a failure is standardized, which can change its Unicode form but not the item.
                XCTAssertEqual(physicalPath(marked), hidden.path)
                XCTAssertEqual(describe(marked), f.foreign.text)
                XCTAssertTrue(description.contains(L10n.string("file.error.uncertainPath", marked.path)), description)
                XCTAssertEqual(failure?.affectedPaths.filter { $0.lastPathComponent == hidden.lastPathComponent }.count, 1)
            }
        }
    }

    // MARK: Changed sources

    func testSourceChangedAroundTheClone() async throws {
        for place in Place.allCases {
            for (before, after) in [(true, false), (false, true), (true, true)] {
                let f = try fixture(place), file = f.file, text = FileLog()
                let failure = await f.copy(clone: { _, _, real in
                    if before { text.run { try overwrite(file, at: 10, with: "before") } }
                    text.run { text.contents = try Data(contentsOf: file) }
                    let code = real()
                    if after { text.run { try overwrite(file, at: 10, with: "after") } }
                    return code
                })
                XCTAssertNil(text.error)
                guard before && after else {
                    // The clone matches one of the two complete states.
                    XCTAssertNil(failure, failure?.localizedDescription ?? "")
                    XCTAssertEqual(try Data(contentsOf: f.output), text.contents)
                    continue
                }
                let hidden = try XCTUnwrap(f.clones.urls.first)
                assertUncertain(failure, .copySourceChanged(file), [hidden], others: place == .folder ? [f.item] : [])
                XCTAssertEqual(try Data(contentsOf: hidden), text.contents)
            }
        }
    }

    /// Guards existing behaviour, now also for sparse copies. Only a comparison and a mirror check the source again.
    func testSourceChangedDuringTheCopy() async throws {
        for isSparse in [false, true] {
            for isMirror in [nil, false, true] as [Bool?] {
                let f = try fixture(), file = f.file, size = 4 * mebibyte
                try makeSparseFile(file, holes: isSparse ? [(2 * mebibyte, mebibyte)] : [])
                let original = try Data(contentsOf: file), once = OnceFlag(), text = FileLog(), log = ProgressLog()
                // This data was already copied.
                @Sendable func change(_ value: FileOperationProgress) {
                    log.append(value)
                    guard let bytes = value.completedBytes, bytes > 0, bytes < size, once.claim() else { return }
                    text.run { try overwrite(file, at: 10, with: "changed") }
                }
                let description = "sparse: \(isSparse), mirror: \(isMirror.map { "\($0)" } ?? "ordinary copy")"
                if let isMirror {
                    let (plan, store) = try await folderCopy(f, isMirror: isMirror)
                    do {
                        _ = try await FolderCopyReceipt.execute(plan, progress: change, resolveConflict: nil, mirrorJournalStore: store)
                        XCTFail(description)
                    } catch {
                        XCTAssertEqual(error as? FolderCopyError, .sourceChanged(plan.files[0].sourceURL), description)
                    }
                    XCTAssertEqual(try listedNames(atPath: f.target.path), [], description)
                    XCTAssertEqual(try store.active(), [], description)
                } else {
                    let failure = await f.copy(clone: { _, _, _ in EXDEV }, progress: change)
                    XCTAssertNil(failure, "\(description): \(failure?.localizedDescription ?? "")")
                    XCTAssertEqual(try Data(contentsOf: f.output), original, description)
                    log.assertComplete(Int64(size), description)
                }
                XCTAssertTrue(once.isClaimed, "\(description): there was no report in the middle")
                XCTAssertNil(text.error)
                XCTAssertNotEqual(try Data(contentsOf: file), original, description)
            }
        }
    }

    func testReplacedSourceIsNotCopiedInstead() async throws {
        for unsupported in [false, true] {
            let f = try fixture(.folder), file = f.file, root = f.root
            let failure = await f.copy(clone: { _, _, real in
                replaceFile(at: file, with: "other", temporary: root)
                return unsupported ? ENOTSUP : real()
            })
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            XCTAssertEqual(try Data(contentsOf: f.output), f.contents)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "other")
        }
    }

    /// Nothing is flushed, so the data and the map of holes exist only in memory.
    func testUnflushedSourceIsCopiedCompletely() async throws {
        for isSparse in [false, true] {
            for isMapped in [false, true] {
                for _ in 0..<5 {
                    let f = try fixture(), size = 4 * mebibyte
                    try makeSparseFile(f.file, holes: isSparse ? [(mebibyte, 2 * mebibyte)] : [])
                    let descriptor = open(f.file.path, O_RDWR), data = randomData(9_000)
                    defer { close(descriptor) }
                    let offset = mebibyte + 4_096 * Int.random(in: 1..<400) + 77
                    var memory: UnsafeMutableRawPointer?
                    if isMapped {
                        memory = try XCTUnwrap(mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0))
                        XCTAssertNotEqual(memory, MAP_FAILED)
                        data.withUnsafeBytes { memory?.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
                    } else {
                        XCTAssertEqual(data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, off_t(offset)) }, data.count)
                    }
                    defer { if let memory { munmap(memory, size) } }
                    makeOld(f.file)
                    let failure = await f.copy(clone: { isSparse ? EXDEV : $2() })
                    XCTAssertNil(failure, failure?.localizedDescription ?? "")
                    XCTAssertEqual(f.clones.urls.count, 1)
                    let copy = try Data(contentsOf: f.output)
                    XCTAssertEqual(copy, try Data(contentsOf: f.file), "sparse: \(isSparse), mapped: \(isMapped)")
                    XCTAssertEqual(copy[offset..<offset + data.count], data)
                }
            }
        }
    }

    // MARK: Cancellation and progress

    func testCancellationLeavesNothingAndReportsNothingMore() async throws {
        enum Moment: CaseIterable { case beforeClone, duringClone, afterClone, betweenClones, sparse, onlyHoles }
        for place in Place.allCases {
            for moment in Moment.allCases where moment != .betweenClones || place == .folder {
                let f = try fixture(place), original = describe(f.item), log = ProgressLog(), history = OperationHistory()
                if moment == .betweenClones {
                    let other = f.file.deletingLastPathComponent().appendingPathComponent("other")
                    try Data("other".utf8).write(to: other)
                    makeOld(other)
                }
                if moment == .sparse { try makeSparseFile(f.file, holes: [(4_096, 4 * mebibyte - 4_096)]) }
                if moment == .onlyHoles { try makeSparseFile(f.file, holes: [(0, 4 * mebibyte)]) }
                @Sendable func cancel() { withUnsafeCurrentTask { $0?.cancel() } }
                // The last checkpoint before the clone.
                let last = place == .file ? 2 : place == .replace ? 3 : 4
                let atCheckpoint: @Sendable (Int) -> Void = { if moment == .beforeClone, $0 == last { cancel() } }
                let failure = await f.copy(clone: { _, _, real in
                    if moment == .sparse || moment == .onlyHoles { cancel(); return EXDEV }
                    if moment == .duringClone { cancel() }
                    let code = real()
                    if moment == .afterClone { cancel() }
                    return code
                }, history: history, progress: { value in
                    log.append(value)
                    if moment == .betweenClones, (value.completedBytes ?? 0) > 0 { cancel() }
                }, atCheckpoint: moment == .beforeClone ? atCheckpoint : nil)
                let description = "\(place) \(moment)"
                XCTAssertEqual(failure?.wasCancellation, true, description)
                XCTAssertEqual(failure?.disposition, .clean, "\(description): \(failure?.localizedDescription ?? "no error")")
                XCTAssertEqual(f.clones.urls.count, moment == .beforeClone ? 0 : 1, description)
                XCTAssertEqual(log.values.filter { ($0.completedBytes ?? 0) > 0 }.count, moment == .betweenClones ? 1 : 0, description)
                XCTAssertEqual(describe(f.item), original, description)
                XCTAssertEqual(try listedNames(atPath: f.target.path), original == nil ? [] : ["item"], description)
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    func testProgressEndsAtTheTotalAndNeverGoesBack() async throws {
        for place in Place.allCases {
            for (unsupported, isSparse) in [(false, false), (true, false), (true, true)] {
                for grows in [false, true] where !grows || !unsupported || isSparse {
                    let f = try fixture(place), log = ProgressLog(), once = OnceFlag()
                    let files = place == .folder ? ["1", "2", "3"].map { f.file.deletingLastPathComponent().appendingPathComponent($0) }
                        : ["1", "2", "3"].map { f.source.appendingPathComponent($0) }
                    for file in files { try makeSparseFile(file, holes: isSparse ? [(mebibyte, 2 * mebibyte)] : []) }
                    // The source grows after the total was planned.
                    let failure = await f.copy([f.item(in: f.source)] + (place == .folder ? [] : files), clone: { _, _, real in
                        if grows, once.claim() {
                            for file in files {
                                try? append(randomData(3 * 1_024 * 1_024), to: file)
                                makeOld(file)
                            }
                        }
                        return unsupported ? ENOTSUP : real()
                    }, progress: log.append)
                    let description = "\(place), ordinary: \(unsupported), sparse: \(isSparse), grows: \(grows)"
                    XCTAssertNil(failure, "\(description): \(failure?.localizedDescription ?? "")")
                    log.assertComplete(Int64(12 * mebibyte + f.contents.count), description)
                    // One report for each file and one for each item.
                    if !unsupported { XCTAssertEqual(log.values.count, place == .folder ? 5 : place == .file ? 8 : 9, description) }
                }
            }
        }
    }

    // MARK: Metadata and names

    func testCopyKeepsAttributesAndAClonesBirthTime() async throws {
        for unsupported in [false, true] {
            let f = try fixture()
            for name in ["plain", "s#S", "p#P", "n#N", "c#C", "b#B", "x#X"] {
                let value = "value of \(name)"
                XCTAssertEqual(setxattr(f.file.path, "rc.test." + name, value, value.utf8.count, 0, 0), 0, name)
            }
            let fork = randomData(70_000)
            XCTAssertEqual(fork.withUnsafeBytes { setxattr(f.file.path, XATTR_RESOURCEFORK_NAME, $0.baseAddress, $0.count, 0, 0) }, 0)
            let mark = "0083;5f000000;RangeCommanderTests;11111111-2222-3333-4444-555555555555"
            XCTAssertEqual(setxattr(f.file.path, "com.apple.quarantine", mark, mark.utf8.count, 0, 0), 0)
            let dates = [1_000_000_000, 1_100_000_000].map { Date(timeIntervalSince1970: $0) }
            try FileManager.default.setAttributes([.creationDate: dates[0], .modificationDate: dates[1], .posixPermissions: 0o640],
                                                  ofItemAtPath: f.file.path)
            let expected = attributes(f.file), source = try status(f.file)
            let failure = await f.copy(clone: { unsupported ? ENOTSUP : $2() })
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            var copied = attributes(f.output)
            let copy = try status(f.output)
            XCTAssertEqual(expected.filter { $0.key.hasPrefix("rc.test.") }.count, 7)
            XCTAssertEqual(copied[XATTR_RESOURCEFORK_NAME], fork)
            // Only `fcopyfile` changes this value.
            XCTAssertEqual(copied["com.apple.quarantine"] == expected["com.apple.quarantine"], !unsupported)
            copied["com.apple.quarantine"] = expected["com.apple.quarantine"]
            XCTAssertEqual(copied, expected)
            XCTAssertEqual(copy.st_mode, source.st_mode)
            XCTAssertEqual(copy.st_mtimespec.tv_sec, source.st_mtimespec.tv_sec)
            XCTAssertEqual(copy.st_mtimespec.tv_nsec, source.st_mtimespec.tv_nsec)
            if !unsupported { XCTAssertEqual(copy.st_birthtimespec.tv_sec, source.st_birthtimespec.tv_sec) }
        }
    }

    func testNamesKeepTheirExactBytes() async throws {
        let names = ["žluťoučký".precomposedStringWithCanonicalMapping, "kůň".decomposedStringWithCanonicalMapping, "\u{301}mark"]
        var outputs: [[[UInt8]]] = []
        for unsupported in [false, true] {
            let f = try fixture(.folder), folder = f.item(in: f.source).path + "/" + names[0]
            XCTAssertEqual(mkdir(folder, 0o755), 0)
            for parent in [f.source.path, folder] { for name in names { try write("data", toPath: parent + "/" + name) } }
            let failure = await f.copy([f.item(in: f.source)] + names.map { URL(exactPath: f.source.path + "/" + $0) },
                                       clone: { unsupported ? ENOTSUP : $2() })
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            XCTAssertEqual(f.clones.urls.count, 1 + 2 * names.count)
            func bytes(_ path: String) throws -> [[UInt8]] { try listedNames(atPath: path).map { Array($0.utf8) } }
            XCTAssertEqual(try bytes(f.item.path + "/" + names[0]), try bytes(folder))
            outputs.append(try bytes(f.target.path))
        }
        // Foundation can change the names of the selected items. That must stay the same.
        XCTAssertEqual(outputs[0], outputs[1])
    }

    /// On a Mac volume, "._name" is a file like any other. Only a collision at its final name can be skipped.
    func testAttributeFileIsSkippedOnlyIfItsFinalNameIsTaken() async throws {
        for problem in ["none", "final", "hidden"] {
            let f = try fixture(.folder), folder = f.file.deletingLastPathComponent()
            let header = Data([0x00, 0x05, 0x16, 0x07] + [UInt8](repeating: 0, count: 100))
            try header.write(to: folder.appendingPathComponent("._child"))
            makeOld(folder.appendingPathComponent("._child"))
            let isReserved: @Sendable (URL) -> Bool = { $0.lastPathComponent == "._child" }
            let failure = await f.copy(clone: { source, _, real in
                var info = stat()
                let isAttributeFile = fstat(source, &info) == 0 && info.st_size == header.count
                return problem == "hidden" && isAttributeFile ? EEXIST : real()
            }, rename: { _, final, real in
                if problem == "final", isReserved(final) { f.put(.file, at: final) }
                return real()
            })
            if problem == "hidden" {
                XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "The file was skipped")
                XCTAssertTrue(f.clones.urls.contains { failure?.message == FileManagerError.destinationExists($0).localizedDescription })
                XCTAssertEqual(try listedNames(atPath: f.target.path), [])
                continue
            }
            XCTAssertNil(failure, failure?.localizedDescription ?? "")
            let copy = f.item.appendingPathComponent("._child")
            XCTAssertEqual(try listedNames(atPath: f.item.path), ["._child", "child"])
            if problem == "final" { XCTAssertEqual(describe(copy), f.foreign.text) } else {
                XCTAssertEqual(try Data(contentsOf: copy), header)
            }
        }
    }

    // MARK: Helpers

    private func skipIfRoot() throws { try XCTSkipIf(geteuid() == 0, "root ignores permissions") }

    private func fixture(_ place: Place = .file) throws -> CloneFixture {
        let f = try CloneFixture(place, in: fixtureParent)
        let root = f.root
        addTeardownBlock { removeFixture(root) }
        return f
    }

    private func assertClean(_ failure: LocalCopyExecutionFailure?, _ expected: FileManagerError, _ description: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        let message = "\(description): \(failure?.localizedDescription ?? "no error")"
        XCTAssertEqual(failure.map { unified($0.localizedDescription) }, unified(expected.localizedDescription), message, file: file, line: line)
        XCTAssertEqual(failure?.disposition, .clean, message, file: file, line: line)
        XCTAssertEqual(failure?.affectedPaths, [], message, file: file, line: line)
    }

    /// `others` are known leftovers. Only `paths` are uncertain.
    private func assertUncertain(_ failure: LocalCopyExecutionFailure?, _ cause: FileManagerError, _ paths: [URL],
                                 others: [URL] = [], _ description: String = "",
                                 file: StaticString = #filePath, line: UInt = #line) {
        let message = "\(description): \(failure?.localizedDescription ?? "no error")"
        XCTAssertEqual(failure.map { unified($0.message) }, unified(cause.localizedDescription), message, file: file, line: line)
        XCTAssertEqual(failure?.disposition, .partialUncertain, message, file: file, line: line)
        XCTAssertEqual(failure?.affectedPaths.map(physicalPath), (paths + others).map(\.path), message, file: file, line: line)
        XCTAssertEqual(failure?.uncertainPaths.map(physicalPath), paths.map(\.path), message, file: file, line: line)
    }

    private func unified(_ text: String) -> String { text.replacingOccurrences(of: "/private/var/", with: "/var/") }
}

// MARK: - Fixture

/// Where the cloned file belongs. In a folder it is the only child, and a replacement has an original.
private enum Place: CaseIterable { case file, folder, replace }

/// What another app puts at a name. Our item there is first moved away.
private enum Foreign { case file, changedClone, olderClone, newerClone, link, brokenLink, folder, pipe, hardLink, nothing }

/// `copy` and `operations` are the only ways to run a copy, and their Trash is a folder in here.
private final class CloneFixture: @unchecked Sendable {
    typealias CloneHook = @Sendable (_ source: Int32, _ hidden: URL, _ real: () -> Int32) -> Int32
    typealias RenameHook = @Sendable (_ hidden: URL, _ final: URL, _ real: () -> Int32) -> Int32

    let root: URL, contents = randomData(20_000), clones = URLLog()
    private(set) var foreign: (url: URL?, text: String?) = (nil, nil)
    private let place: Place

    var source: URL { url("source") }
    var target: URL { url("target") }
    var trash: URL { url("test-trash") }
    var missing: URL { url("missing") }
    /// The cloned file and its final place.
    var file: URL { place == .folder ? url("source/item/child") : url("source/item") }
    var output: URL { place == .folder ? url("target/item/child") : item }
    var item: URL { item(in: target) }
    func item(in folder: URL) -> URL { URL(exactPath: folder.path + "/item") }
    private func url(_ path: String) -> URL { URL(exactPath: root.path + "/" + path) }

    init(_ place: Place, in parent: URL) throws {
        self.place = place
        root = FileDropPlanner.physicalSystemAliasURL(parent.appendingPathComponent("RCCloneCopy-\(UUID())"))
        for folder in [root, source, target, trash] + (place == .folder ? [item(in: source)] : []) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try contents.write(to: file)
        makeOld(file)
        if place == .replace { try Data("original".utf8).write(to: item) }
        guard clonefile(file.path, url("older").path, 0) == 0 else { throw POSIXError(.ENOTSUP) }
    }

    func calls(clone: @escaping CloneHook = { $2() }, rename: @escaping RenameHook = { $2() }) -> FileOperationCalls {
        let real = FileOperationCalls(), clones = clones, trash = trash
        return FileOperationCalls(renameExclusively: { folder, name, newFolder, newName in
            rename(location(of: name, in: folder), location(of: newName, in: newFolder)) { real.renameExclusively(folder, name, newFolder, newName) }
        }, clone: { source, folder, name in
            let hidden = location(of: name, in: folder)
            clones.append(hidden)
            return clone(source, hidden) { real.clone(source, folder, name) }
        }, trash: { original in
            let trashed = trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: original, to: trashed)
            return trashed
        })
    }

    @MainActor
    func operations(_ calls: FileOperationCalls, history: OperationHistory? = nil) -> SafeFileOperations {
        SafeFileOperations(history: history ?? OperationHistory(), calls: calls)
    }

    /// The call that F5 makes. Every collision is replaced. Returns nil if everything was copied.
    /// `atCheckpoint` runs whenever the copy could be paused and gets the number of that place.
    @MainActor
    func copy(_ sources: [URL]? = nil, to target: URL? = nil, clone: @escaping CloneHook = { $2() },
              rename: @escaping RenameHook = { $2() }, name: String? = nil, history: OperationHistory? = nil,
              progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in },
              atCheckpoint: (@Sendable (Int) -> Void)? = nil) async -> LocalCopyExecutionFailure? {
        let sources = sources ?? [item(in: source)], target = target ?? self.target
        let checkpoints = atCheckpoint.map(Checkpoints.init)
        do {
            try await LocalTransferControl.$current.withValue(checkpoints?.control) {
                _ = try await operations(calls(clone: clone, rename: rename), history: history).copyAsync(
                    sources, to: target, expectedSourceIdentities: sources.map { try .capture(at: $0) },
                    expectedTargetIdentity: .capture(at: target), destinationName: name,
                    progress: progress, resolveConflict: { _, _ in .init(choice: .replace) })
            }
            return nil
        } catch let failure as LocalCopyExecutionFailure {
            return failure
        } catch {
            XCTFail("\(error)")
            return nil
        }
    }

    /// Acts like another app and remembers the item.
    func put(_ kind: Foreign, at url: URL) {
        let path = url.path, older = self.url("older").path
        _ = rename(path, root.path + "/moved-" + UUID().uuidString)
        let code: Int32 = switch kind {
        case .file: copyfile(file.path, path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL))
        case .changedClone: clonefile(file.path, path, 0)
        case .olderClone: rename(older, path)
        case .newerClone: clonefile(file.path, path, 0)
        case .link: symlink(file.path, path)
        case .brokenLink: symlink(missing.path, path)
        case .folder: mkdir(path, 0o755)
        case .pipe: mkfifo(path, 0o600)
        case .hardLink: link(file.path, path)
        case .nothing: 0
        }
        XCTAssertEqual(code, 0, "\(kind): \(String(cString: strerror(errno)))")
        if kind == .changedClone { XCTAssertNoThrow(try append(Data("changed".utf8), to: url)) }
        foreign = (url, describe(url))
    }
}

/// Stops a copy at each of its checkpoints and lets it continue.
private final class Checkpoints: @unchecked Sendable {
    private(set) var control: LocalTransferControl?
    private var count = 0

    init(_ action: @escaping @Sendable (Int) -> Void) {
        control = LocalTransferControl { [weak self] in
            guard let self else { return }
            count += 1
            control?.resume()
            action(count)
            control?.pause()
        }
        control?.pause()
    }
}

private final class URLLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []
    var urls: [URL] { lock.withLock { storage } }
    func append(_ url: URL) { lock.withLock { storage.append(url) } }
}

private final class FileLog: @unchecked Sendable {
    var contents = Data()
    private(set) var error: Error?
    func run(_ body: () throws -> Void) { do { try body() } catch { self.error = error } }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [FileOperationProgress] = []
    var values: [FileOperationProgress] { lock.withLock { storage } }
    @Sendable func append(_ value: FileOperationProgress) { lock.withLock { storage.append(value) } }

    func assertComplete(_ total: Int64, _ description: String, file: StaticString = #filePath, line: UInt = #line) {
        // Moving replaced originals to the Trash is reported without bytes.
        let values = values, bytes = values.compactMap(\.completedBytes), items = values.map(\.completed)
        XCTAssertEqual(bytes, bytes.sorted(), description, file: file, line: line)
        XCTAssertEqual(items, items.sorted(), description, file: file, line: line)
        XCTAssertEqual(bytes.last, total, description, file: file, line: line)
        XCTAssertEqual(values.compactMap(\.totalBytes), bytes.map { _ in total }, description, file: file, line: line)
        XCTAssertEqual(values.last?.completed, values.last?.total, description, file: file, line: line)
    }
}

private func location(of name: String, in folder: Int32) -> URL {
    var path = [CChar](repeating: 0, count: Int(PATH_MAX))
    XCTAssertEqual(fcntl(folder, F_GETPATH, &path), 0)
    return URL(exactPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + "/" + name)
}

/// The inode, type and contents of an item, or nil if there is none. Never follows a link or opens a pipe.
private func describe(_ url: URL) -> String? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    let contents: String
    switch info.st_mode & S_IFMT {
    case S_IFREG: contents = (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).description } ?? "unreadable"
    case S_IFLNK: contents = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "unreadable"
    case S_IFDIR: contents = "\((try? listedNames(atPath: url.path)) ?? ["unreadable"])"
    default: contents = ""
    }
    return "\(info.st_ino) \(String(info.st_mode, radix: 8)) \(contents)"
}

private func status(_ url: URL) throws -> stat {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

/// Every extended attribute, except for one that the system adds by itself.
private func attributes(_ url: URL) -> [String: Data] {
    var names = [CChar](repeating: 0, count: 8_192)
    let length = listxattr(url.path, &names, names.count, XATTR_NOFOLLOW)
    var result: [String: Data] = [:]
    for name in names.prefix(max(0, length)).split(separator: 0).map({ String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) })
    where name != "com.apple.provenance" {
        var value = Data(count: 100_000)
        let size = value.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        result[name] = value.prefix(max(0, size))
    }
    return result
}

private func useOtherGroup(_ url: URL) throws {
    var groups = [gid_t](repeating: 0, count: 64)
    let count = getgroups(Int32(groups.count), &groups), current = try status(url).st_gid
    for group in groups.prefix(Int(max(0, count))) where group != current {
        if chown(url.path, uid_t.max, group) == 0 { return }
    }
    XCTFail("The user is in no other group")
}

private func write(_ text: String, toPath path: String) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    defer { close(descriptor) }
    guard Darwin.write(descriptor, text, text.utf8.count) == text.utf8.count else { throw POSIXError(.EIO) }
    makeOld(URL(exactPath: path))
}

private func overwrite(_ url: URL, at offset: UInt64, with text: String) throws {
    let handle = try FileHandle(forWritingTo: url)
    try handle.seek(toOffset: offset)
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
}

private func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
    try handle.close()
}

private func runTool(_ tool: String, _ arguments: [String]) throws {
    let process = try Process.run(URL(fileURLWithPath: tool), arguments: arguments)
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
}

// MARK: - Shared with the disk images

/// The same for a file and its clones. Zero if the volume has no such ID.
func cloneID(_ url: URL) -> UInt64 {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
    var reply = [UInt32](repeating: 0, count: 3)
    let options = UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)
    guard getattrlist(url.path, &request, &reply, 12, options) == 0 else { return 0 }
    return UInt64(reply[1]) | UInt64(reply[2]) << 32
}

/// Only a file that has not changed in the last seconds is cloned. This flushes nothing.
func makeOld(_ url: URL) { setModified(url, secondsFromNow: -3_600) }

func setModified(_ url: URL, secondsFromNow seconds: Int) {
    let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: time(nil) + seconds, tv_nsec: 123_456_789)]
    XCTAssertEqual(utimensat(AT_FDCWD, url.path, times, AT_SYMLINK_NOFOLLOW), 0, String(cString: strerror(errno)))
}

/// Random data with holes, which must be aligned to 4096 bytes. Replaces the file and makes it old.
func makeSparseFile(_ url: URL, size: Int = 4 * 1_024 * 1_024, holes: [(Int, Int)], extra: Int = 0) throws {
    try randomData(size + extra).write(to: url)
    let descriptor = open(url.path, O_RDWR | O_NOFOLLOW)
    defer { close(descriptor) }
    for (offset, length) in holes {
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(offset), fp_length: off_t(length))
        XCTAssertEqual(fcntl(descriptor, F_PUNCHHOLE, &hole), 0, String(cString: strerror(errno)))
    }
    XCTAssertEqual(fsync(descriptor), 0)
    makeOld(url)
}

func allocatedBytes(_ url: URL) throws -> Int {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
    defer { close(descriptor) }
    var info = stat()
    guard fsync(descriptor) == 0, fstat(descriptor, &info) == 0 else { throw POSIXError(.EIO) }
    return Int(info.st_blocks) * 512
}
