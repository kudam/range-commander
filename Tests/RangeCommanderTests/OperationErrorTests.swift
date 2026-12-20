import Darwin
import Foundation
import LibArchiveBridge
import XCTest
import ZIPFoundation
@testable import RangeCommander

/// Errors must name the real cause and item, and a leftover only if something is there.
/// Every test uses only its own files, and every copy its own Trash, see `Fixture.operations`.
@MainActor
final class OperationErrorTests: XCTestCase {
    // MARK: Reading and writing

    func testUnreadableSourceIsNamed() async throws {
        try skipIfRoot()
        for replaces in [false, true] {
            for path in ["item", "item/child", "item/folder"] {
                let f = try fixture(), item = f.source.appendingPathComponent("item")
                let locked = f.source.appendingPathComponent(path)
                if path == "item" { try write("secret", to: item) } else {
                    try makeFolder(item)
                    try write("child", to: item.appendingPathComponent("child"))
                    try makeFolder(item.appendingPathComponent("folder"))
                }
                if replaces { try write("original", to: f.item) }
                try await verifyUnreadable(locked, item, f)
            }
            // The whole folder.
            let f = try fixture(), item = f.source.appendingPathComponent("item")
            try makeFolder(item)
            if replaces { try write("original", to: f.item) }
            try await verifyUnreadable(item, item, f)
        }
    }

    private func verifyUnreadable(_ locked: URL, _ item: URL, _ f: Fixture) async throws {
        let before = try treeDescription(f.target)
        XCTAssertEqual(chmod(locked.path, 0), 0)
        let failure = await f.copy([item])
        assertFailure(failure, FileManagerError.readFailed(locked, EACCES))
        XCTAssertEqual(try treeDescription(f.target), before, locked.path)
    }

    func testReadOnlyDestinationIsNamed() async throws {
        try skipIfRoot()
        for replaces in [false, true] {
            for kind in ["file", "empty folder", "folder"] {
                let f = try fixture(), item = f.source.appendingPathComponent("item")
                if kind == "file" { try write("new", to: item) } else { try makeFolder(item) }
                if kind == "folder" { try write("new", to: item.appendingPathComponent("child")) }
                if replaces { try write("original", to: f.item) }
                let before = try treeDescription(f.target)
                XCTAssertEqual(chmod(f.target.path, 0o555), 0)
                let failure = await f.copy([item])
                assertFailure(failure, FileManagerError.writeFailed(f.item, EACCES))
                XCTAssertEqual(try treeDescription(f.target), before, "\(kind), replaces: \(replaces)")
            }
        }
    }

    /// The folder was readable before the copy started, so `copyfile` itself finds the error.
    func testFolderThatBecomesUnreadableIsNotADestinationError() async throws {
        try skipIfRoot()
        let f = try fixture(), item = f.source.appendingPathComponent("item")
        let folders = ["a", "b"].map { item.appendingPathComponent($0) }
        try makeFolder(item)
        for folder in folders {
            try makeFolder(folder)
            try write("child", to: folder.appendingPathComponent("child"))
        }
        let output = f.item, once = OnceFlag(), locked = LockedFolder()
        let failure = await f.copy([item], progress: { value in
            guard (value.completedBytes ?? 0) > 0, once.claim() else { return }
            // Only the other folder was not copied yet.
            guard let other = folders.first(where: {
                !FileManager.default.fileExists(atPath: output.appendingPathComponent($0.lastPathComponent).path)
            }) else { return }
            locked.url = other
            _ = chmod(other.path, 0)
        })
        let folder = try XCTUnwrap(locked.url, "Both folders already existed in the target")
        let message = failure?.localizedDescription ?? "no error"
        let sourceErrors = [FileManagerError.readFailed(folder, EACCES), .copyFailed(folder, EACCES)]
        XCTAssertTrue(sourceErrors.contains { unified($0.localizedDescription) == unified(message) }, message)
        XCTAssertEqual(failure?.disposition, .clean)
        XCTAssertEqual(failure?.affectedPaths, [])
        XCTAssertEqual(try treeDescription(f.target), [:])
    }

    func testOtherWriteErrorsNameTheDestination() async throws {
        for code in [EROFS, ENOSPC, EDQUOT, EIO, EPERM] {
            // Replace.
            let f = try fixture(), source = try f.makeSource()
            try write("original", to: f.item)
            let before = try treeDescription(f.target)
            let swap = await f.copy([source], calls: FileOperationCalls(swap: { _, _ in code }))
            assertFailure(swap, FileManagerError.writeFailed(f.item, code))
            XCTAssertEqual(try treeDescription(f.target), before)

            // The original cannot be set aside on a volume without an exchange.
            let refuses = renameHook { _, _, _ in code }
            let aside = await f.copy([source], calls: FileOperationCalls(
                swap: { _, _ in ENOTSUP }, renameExclusively: refuses, clone: withoutClones.clone))
            assertFailure(aside, FileManagerError.moveFailed(f.item, code))
            XCTAssertEqual(try treeDescription(f.target), before)

            // A marked copy without a collision.
            let g = try fixture()
            let marked = await g.copyMarked([try g.makeSource()], calls: FileOperationCalls(renameExclusively: refuses))
            assertFailure(marked, FileManagerError.writeFailed(g.item, code))
            XCTAssertEqual(try treeDescription(g.target), [:])
        }
    }

    /// Only these codes can come just from writing.
    func testCopyErrorsNameASideOnlyIfItIsKnown() {
        let source = URL(exactPath: "/source"), destination = URL(exactPath: "/destination")
        for code in [ENOSPC, EDQUOT, EROFS, EFBIG] {
            guard case .writeFailed(destination, code) = FileManagerError.copying(source, to: destination, code) else {
                XCTFail("\(code)"); continue
            }
        }
        for code in [EIO, EACCES, EPERM, ENOMEM, EINVAL] {
            guard case .copyFailed(source, code) = FileManagerError.copying(source, to: destination, code) else {
                XCTFail("\(code)"); continue
            }
        }
    }

    /// The copy is prepared in a hidden folder, but the user knows only the final name.
    func testPreparedCopyIsNamedByItsDestination() async throws {
        let f = try fixture(), source = try f.makeSource()
        try write("original", to: f.item)
        let failure = await f.copy([source]) { event, staging, _ in
            guard event == "stagingPrepared" else { return }
            throw FileManagerError.writeFailed(staging.appendingPathComponent("child"), EIO)
        }
        assertFailure(failure, FileManagerError.writeFailed(f.item.appendingPathComponent("child"), EIO))

        let staging = URL(exactPath: "/private/var/target/.range-commander-recovery-1/item")
        let item = URL(exactPath: "/var/target/new")
        XCTAssertEqual(URL(exactPath: "/var/target/.range-commander-recovery-1/item/a/b").moved(from: staging, to: item)?.path,
                       "/var/target/new/a/b")
        XCTAssertEqual(URL(exactPath: "/var/target/.range-commander-recovery-1").moved(from: staging, to: item)?.path, item.path)
        XCTAssertNil(URL(exactPath: "/var/target/.range-commander-recovery-2/item").moved(from: staging, to: item))
        let backup = FileManagerError.rollbackFailed(staging).reported { $0.moved(from: staging, to: item) }
        guard case .rollbackFailed(staging) = backup else { return XCTFail("\(backup)") }
    }

    func testReportedPathKeepsTheExactBytes() async throws {
        try skipIfRoot()
        for name in ["příliš".precomposedStringWithCanonicalMapping, "příliš".decomposedStringWithCanonicalMapping] {
            let f = try fixture(), folder = f.source.appendingPathComponent("item")
            try makeFolder(folder)
            let descriptor = open(folder.path + "/" + name, O_WRONLY | O_CREAT | O_EXCL, 0)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            close(descriptor)
            let failure = await f.copy([folder])
            XCTAssertNotNil(Data((failure?.message ?? "").utf8).range(of: Data(name.utf8)), failure?.message ?? "no error")
            XCTAssertTrue(failure?.message.contains(String(cString: strerror(EACCES))) == true)
            XCTAssertEqual(try treeDescription(f.target), [:])
        }
    }

    // MARK: Checks

    func testCheckThatCannotBeDoneIsNotAChange() async throws {
        try skipIfRoot()
        // The folder with the source cannot be searched any more.
        let f = try fixture(), source = try f.makeSource(), folder = f.source.path
        try write("original", to: f.item)
        let before = try treeDescription(f.target)
        let failure = await f.copy([source]) { event, _, _ in
            if event == "stagingPrepared" { _ = chmod(folder, 0) }
        }
        XCTAssertEqual(chmod(folder, 0o755), 0)
        assertFailure(failure, FileManagerError.checkFailed(source, EACCES))
        XCTAssertEqual(try treeDescription(f.target), before)

        // Opening a folder without following links needs to read every folder above it.
        let g = try fixture(), outer = g.root.appendingPathComponent("outer"), target = outer.appendingPathComponent("target")
        let item = try g.makeSource()
        try makeFolder(outer)
        try makeFolder(target)
        XCTAssertEqual(chmod(outer.path, 0o111), 0)
        let expected = FileManagerError.checkFailed(target, EACCES)
        assertFailure(await g.copy([item], to: target), expected)
        let identities = [try FileObjectIdentity.capture(at: item)]
        do {
            try await g.operations().moveAsync([item], to: target, expectedSourceIdentities: identities,
                                               expectedTargetIdentity: .capture(at: target), progress: { _ in })
            XCTFail("The move should have failed")
        } catch { XCTAssertEqual(error.localizedDescription, expected.localizedDescription) }
        XCTAssertEqual(chmod(outer.path, 0o755), 0)
        XCTAssertEqual(try treeDescription(outer).keys.sorted(), ["target"])
        XCTAssertTrue(identities[0].matches(at: item))

        // The destination and its folder.
        XCTAssertEqual(chmod(outer.path, 0), 0)
        defer { _ = chmod(outer.path, 0o755) }
        assertThrows(.checkFailed(target, EACCES)) {
            try FileOperationEngine.validateIdentityBoundDestination(
                target.appendingPathComponent("item"), in: target, expectedTargetIdentity: nil, mustBeAbsent: true)
        }
        assertThrows(.checkFailed(target, EACCES)) { try PathOccupancy.requireOccupied(target) }
        assertThrows(.checkFailed(target, EACCES)) { try PathOccupancy.requireFree(target) }
        assertThrows(.checkFailed(target, EACCES)) { _ = try FileTreeSnapshot.capture(at: target) }
        assertThrows(.checkFailed(target, EACCES)) { _ = try FileExchange.Directory(target, expected: nil) }
    }

    /// The part of a folder that was read still shows whether it changed.
    func testUnreadableOriginalIsAChangeOnlyIfItReallyChanged() async throws {
        try skipIfRoot()
        for change in ["none", "added", "replaced folder", "replaced item"] {
            let f = try fixture(), source = try f.makeSource()
            let item = f.item, folder = f.item.appendingPathComponent("folder"), aside = f.root.appendingPathComponent("aside")
            try makeFolder(item)
            try makeFolder(folder)
            let failure = await f.copy([source]) { event, _, _ in
                guard event == "stagingPrepared" else { return }
                switch change {
                case "added": try Data().write(to: item.appendingPathComponent("new"))
                case "replaced folder": _ = rename(folder.path, aside.path); _ = mkdir(folder.path, 0o755)
                case "replaced item": _ = rename(item.path, aside.path); _ = mkdir(item.path, 0)
                default: break
                }
                _ = chmod(folder.path, 0)
            }
            assertFailure(failure, change == "none" ? .readFailed(folder, EACCES) : .itemChangedSinceOperation(item))
            XCTAssertEqual(try listedNames(atPath: f.target.path), ["item"], change)
        }
    }

    func testRealFindingsKeepTheirMessages() async throws {
        for changed in ["source", "original", "link to source folder"] {
            let f = try fixture(), source = try f.makeSource(), root = f.root, folder = f.source, item = f.item
            try write("original", to: item)
            let failure = await f.copy([source]) { event, _, _ in
                guard event == "stagingPrepared" else { return }
                switch changed {
                case "source": replaceFile(at: source, with: "other", temporary: root)
                case "original": replaceFile(at: item, with: "other", temporary: root)
                default:
                    let moved = root.appendingPathComponent("moved")
                    _ = rename(folder.path, moved.path)
                    _ = symlink(moved.path, folder.path)
                }
            }
            assertFailure(failure, .itemChangedSinceOperation(changed == "original" ? item : source))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), changed == "original" ? "other" : "original")
            XCTAssertEqual(try listedNames(atPath: f.target.path), ["item"])
        }

        let f = try fixture(), source = try f.makeSource(), identity = try FileObjectIdentity.capture(at: source)
        let link = f.root.appendingPathComponent("link"), missing = f.source.appendingPathComponent("missing")
        XCTAssertEqual(symlink(f.target.path, link.path), 0)
        for (target, destination) in [(link, link.appendingPathComponent("item")), (missing, missing.appendingPathComponent("item")),
                                      (f.target, f.source.appendingPathComponent("item"))] {
            assertThrows(.unsafeDestination(destination)) {
                try FileOperationEngine.validateIdentityBoundDestination(
                    destination, in: target, expectedTargetIdentity: nil, mustBeAbsent: true)
            }
        }
        for item in [missing, source.appendingPathComponent("child")] {
            XCTAssertThrowsError(try identity.require(at: item, orThrow: Injected())) { XCTAssertTrue($0 is Injected, "\($0)") }
            assertThrows(.sourceMissing(item)) { try PathOccupancy.requireOccupied(item) }
        }
        assertThrows(.itemChangedSinceOperation(missing)) { _ = try FileExchange.Directory(missing, expected: nil) }
        assertThrows(.itemChangedSinceOperation(f.target)) { _ = try FileExchange.Directory(f.target, expected: identity) }

        // An unchanged item that cannot be copied this way did not change.
        let pipe = f.source.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        for (item, expected, error) in [
            (pipe, [try FileObjectIdentity.capture(at: pipe)], FileManagerError.unsupportedItem(pipe)),
            (pipe, [identity], .itemChangedSinceOperation(pipe)), (pipe, nil, .itemChangedSinceOperation(pipe)),
            // A link anywhere in the path is a finding.
            (link, [try FileObjectIdentity.capture(at: link)], .itemChangedSinceOperation(link))
        ] {
            assertThrows(error) {
                try FileOperationEngine.validateIdentityBoundPaths(
                    [item], to: f.target, expectedTargetIdentity: nil, expectedSourceIdentities: expected)
            }
        }
        assertThrows(.unsupportedItem(pipe)) { _ = try FileOperationEngine.itemSizes(in: pipe) }
        assertThrows(.copySourceChanged(missing)) { _ = try FileOperationEngine.itemSizes(in: missing) }
    }

    // MARK: Leftovers

    private enum Leftover: CaseIterable { case file, brokenLink, missing, unreadable, moved }

    func testOnlyARealLeftoverIsShownAndAnUncertainOneIsMarked() async throws {
        try skipIfRoot()
        for leftover in Leftover.allCases {
            for error in [Injected(), CancellationError()] as [any Error & Sendable] {
                let f = try fixture(), source = try f.makeSource()
                let item = f.item, target = f.target, root = f.root, moved = f.root.appendingPathComponent("moved")
                let failure = await f.copy([source]) { event, _, _ in
                    guard event == "afterCopyData" else { return }
                    switch leftover {
                    case .file: replaceFile(at: item, with: "foreign", temporary: root)
                    case .brokenLink: _ = unlink(item.path); _ = symlink("missing", item.path)
                    case .missing: _ = unlink(item.path)
                    case .unreadable: _ = chmod(target.path, 0)
                    case .moved: _ = rename(target.path, moved.path)
                    }
                    throw error
                }
                _ = chmod(target.path, 0o755)
                let isUncertain = leftover == .unreadable || leftover == .moved
                let description = "\(leftover) \(error): \(failure?.localizedDescription ?? "no error")"
                XCTAssertEqual(failure?.message, error.localizedDescription, description)
                XCTAssertEqual(failure?.disposition, .partialUncertain, description)
                XCTAssertEqual(failure?.wasCancellation, error is CancellationError, description)
                XCTAssertEqual(failure?.affectedPaths.map(physicalPath), leftover == .missing ? [] : [item.path], description)
                XCTAssertEqual(failure?.uncertainPaths.map(physicalPath), isUncertain ? [item.path] : [], description)
                if let path = failure?.affectedPaths.first?.path {
                    XCTAssertEqual(failure?.localizedDescription.hasSuffix(L10n.string("file.error.uncertainPath", path)),
                                   isUncertain, description)
                    XCTAssertTrue(failure?.localizedDescription.contains(path) == true, description)
                }
                // Nothing that belongs to another app was removed.
                switch leftover {
                case .file: XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "foreign")
                case .brokenLink: XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: item.path), "missing")
                case .missing: XCTAssertEqual(try treeDescription(target), [:])
                case .unreadable: XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "new")
                case .moved: XCTAssertEqual(try listedNames(atPath: moved.path), ["item"])
                }
            }
        }
    }

    /// FileManager copies links, so their cleanup cannot tell that the folder was moved.
    func testLinkInAMovedFolderIsUncertainWithTheSameDisposition() async throws {
        let f = try fixture(), source = f.source.appendingPathComponent("item")
        XCTAssertEqual(symlink("missing", source.path), 0)
        let target = f.target, moved = f.root.appendingPathComponent("moved")
        let failure = await f.copy([source], isBound: false) { event, _, _ in
            guard event == "afterCopyData" else { return }
            _ = rename(target.path, moved.path)
            throw Injected()
        }
        XCTAssertEqual(failure?.disposition, .clean)
        XCTAssertEqual(failure?.uncertainPaths.map(physicalPath), [f.item.path])
        XCTAssertEqual(failure?.affectedPaths.map(physicalPath), [f.item.path])
        XCTAssertEqual(try listedNames(atPath: moved.path), ["item"])
    }

    // MARK: Failed rollback

    func testFailedRollbackKeepsTheOriginalAndAddsTheCause() async throws {
        let cause = FileManagerError.writeFailed(URL(exactPath: "/cause"), ENOSPC)
        for error in [cause, CancellationError()] as [any Error & Sendable] {
            let f = try fixture(), source = try f.makeSource()
            try write("original", to: f.item)
            let failure = await f.copy([source], calls: FileOperationCalls(swap: { _, _ in ENOTSUP })) { event, _, _ in
                if event == "publishStarting" { throw error }
                if event == "returnStarting" { throw Injected() }
            }
            let description = failure?.localizedDescription ?? "no error"
            XCTAssertEqual(failure?.disposition, .rollbackFailed, description)
            XCTAssertEqual(failure?.wasCancellation, false, description)
            XCTAssertEqual(failure?.cause, error is CancellationError ? nil : cause.localizedDescription)
            XCTAssertEqual(description.contains(cause.localizedDescription), !(error is CancellationError), description)
            let original = try XCTUnwrap(failure?.affectedPaths.first { (try? String(contentsOf: $0, encoding: .utf8)) == "original" })
            XCTAssertTrue(description.contains(original.path), description)
        }
    }

    func testFailedRollbackOfANewItem() async throws {
        for isMissing in [false, true] {
            for error in [Injected(), CancellationError()] as [any Error & Sendable] {
                let f = try fixture(), first = try f.makeSource(), second = f.source.appendingPathComponent("second")
                try write("second", to: second)
                let item = f.item, root = f.root
                let failure = await f.copy([first, second]) { event, source, _ in
                    guard event == "afterCopyData", source.lastPathComponent == "second" else { return }
                    if isMissing { _ = unlink(item.path) } else { replaceFile(at: item, with: "foreign", temporary: root) }
                    throw error
                }
                let expected = isMissing ? FileManagerError.rollbackItemMissing(item) : .rollbackFailed(item)
                assertSameText(failure?.message, expected.localizedDescription, file: #filePath, line: #line)
                XCTAssertEqual(failure?.disposition, .rollbackFailed)
                XCTAssertEqual(failure?.wasCancellation, false)
                XCTAssertEqual(failure?.affectedPaths.map(physicalPath), isMissing ? [] : [item.path])
                XCTAssertEqual(failure?.uncertainPaths, [])
                XCTAssertEqual(failure?.cause, error is CancellationError ? nil : Injected().localizedDescription)
                XCTAssertEqual(try listedNames(atPath: f.target.path), isMissing ? [] : ["item"])
            }
        }
    }

    func testRollbackErrorIsNotItsOwnCause() async throws {
        let f = try fixture(), source = try f.makeSource()
        try write("original", to: f.item)
        let failure = await f.copy([source], losesTrash: true)
        XCTAssertEqual(failure?.disposition, .rollbackFailed)
        XCTAssertNil(failure?.cause)
        XCTAssertEqual(try String(contentsOf: f.item, encoding: .utf8), "original")

        let path = URL(exactPath: "/path"), other = URL(exactPath: "/other")
        let first = LocalCopyExecutionFailure(FileManagerError.rollbackFailed(path), disposition: .rollbackFailed,
                                              affectedPaths: [path]).addingCause(Injected())
        XCTAssertEqual(first.addingCause(CocoaError(.fileNoSuchFile)).cause, Injected().localizedDescription)
        let last = LocalCopyExecutionFailure(FileManagerError.rollbackFailed(other), disposition: .rollbackFailed)
            .addingCause(first).addingAffectedPaths([other], uncertainPaths: [other]).addingValidationReason("reason")
        XCTAssertEqual(last.cause, Injected().localizedDescription)
        XCTAssertEqual(last.uncertainPaths, [other])
        XCTAssertEqual(last.localizedDescription, [FileManagerError.rollbackFailed(other).localizedDescription, "reason",
            Injected().localizedDescription, L10n.string("file.error.uncertainPath", other.path)].joined(separator: " — "))
    }

    // MARK: Move

    /// The code does not show which folder refused the move, so the error names only the item.
    func testMoveErrorNamesTheItemAndBlamesNoFolder() async throws {
        try skipIfRoot()
        for locksSource in [false, true] {
            let f = try fixture(), item = try f.makeSource(), history = OperationHistory()
            let identity = try FileObjectIdentity.capture(at: item), locked = locksSource ? f.source : f.target
            let targetIdentity = try FileObjectIdentity.capture(at: f.target)
            defer { _ = chmod(locked.path, 0o755) }
            func move() async throws {
                try await f.operations(history: history).moveAsync(
                    [item], to: f.target, expectedSourceIdentities: [identity], expectedTargetIdentity: targetIdentity,
                    progress: { _ in })
            }
            XCTAssertEqual(chmod(locked.path, 0o555), 0)
            await assertError(FileManagerError.moveFailed(item, EACCES)) { try await move() }
            XCTAssertTrue(identity.matches(at: item))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "new")
            XCTAssertEqual(try listedNames(atPath: f.target.path), [])
            XCTAssertFalse(history.canUndo)

            // Its Undo.
            XCTAssertEqual(chmod(locked.path, 0o755), 0)
            try await move()
            XCTAssertEqual(chmod(locked.path, 0o555), 0)
            await assertError(FileManagerError.moveFailed(f.item, EACCES)) { try history.undo() }
            XCTAssertTrue(identity.matches(at: f.item))
            XCTAssertEqual(try listedNames(atPath: f.source.path), [])
            XCTAssertEqual(chmod(locked.path, 0o755), 0)
            try history.undo()
            XCTAssertTrue(identity.matches(at: item))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "new")
            XCTAssertEqual(try listedNames(atPath: f.target.path), [])
        }
    }

    /// A missing place keeps the error from Foundation. Its text is only recorded.
    func testMoveToAnOccupiedOrMissingPlaceKeepsTheSystemError() async throws {
        for code in [EEXIST, ENOENT] {
            let f = try fixture(), item = try f.makeSource(), target = f.target, output = f.item
            let moved = f.root.appendingPathComponent("moved"), identity = try FileObjectIdentity.capture(at: item)
            do {
                _ = try await FileOperationEngine.move([item], to: target, progress: { _ in }, fault: { event, _, _ in
                    guard event == "beforeMove" else { return }
                    if code == EEXIST { try Data("foreign".utf8).write(to: output) } else {
                        try FileManager.default.moveItem(at: target, to: moved)
                    }
                })
                XCTFail("The move should have failed with \(code)")
            } catch {
                if code == EEXIST {
                    guard case .destinationExists(let url)? = error as? FileManagerError else {
                        XCTFail("\(error)")
                        continue
                    }
                    XCTAssertEqual(physicalPath(url), physicalPath(output))
                } else {
                    XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain, "\(error)")
                    XCTAssertEqual(FileManagerError.posixCode(of: error), code, "\(error)")
                }
                print("Move with code \(code): \(error.localizedDescription)")
            }
            XCTAssertTrue(identity.matches(at: item))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "new")
            if code == EEXIST { XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "foreign") } else {
                XCTAssertEqual(try listedNames(atPath: moved.path), [])
            }
        }
    }

    // MARK: Rename

    func testRenameErrorNamesTheItemAndTheCause() throws {
        try skipIfRoot()
        let name = "příliš".precomposedStringWithCanonicalMapping
        for code in [EACCES, EROFS] {
            let f = try fixture()
            for item in [name, "other"] {
                let descriptor = open(f.target.path + "/" + item, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                XCTAssertGreaterThanOrEqual(descriptor, 0)
                close(descriptor)
            }
            let before = try listedNames(atPath: f.target.path)
            func url(_ name: String) -> URL { URL(exactPath: f.target.path + "/" + name) }
            let history = OperationHistory()
            // The second plan swaps two names, so it fails while an item has a temporary name.
            for names in [[(name, "new")], [(name, "other"), ("other", name)]] where names.count == 1 || code == EROFS {
                let once = OnceFlag()
                let service = BatchRenameService(history: history, renameExclusively: renameHook { source, target, rename in
                    let isTemporary = source.lastPathComponent.hasPrefix(".mfm-rename-")
                    // The rollback uses the same names, and it must work.
                    let fails = code == EROFS && (names.count == 1 || (isTemporary && target.lastPathComponent == "other"))
                    return fails && once.claim() ? code : rename()
                })
                if code == EACCES { XCTAssertEqual(chmod(f.target.path, 0o555), 0) }
                defer { _ = chmod(f.target.path, 0o755) }
                XCTAssertThrowsError(try service.apply(names.map {
                    RenamePlanItem(original: url($0.0), candidate: url($0.1), status: .ready)
                })) { error in
                    guard case .moveFailed(let item, code)? = error as? FileManagerError else { return XCTFail("\(error)") }
                    XCTAssertTrue(item.lastPathComponent.utf8.elementsEqual(name.utf8), item.path)
                    XCTAssertTrue(error.localizedDescription.contains(String(cString: strerror(code))))
                }
                XCTAssertEqual(try listedNames(atPath: f.target.path).map { Array($0.utf8) }, before.map { Array($0.utf8) })
                XCTAssertFalse(history.canUndo)
            }
        }
    }

    // MARK: Folder comparison

    /// All items are new. The receipt then has no backup, so nothing can reach the Trash.
    func testCopyFromComparisonNamesTheRealCause() async throws {
        try skipIfRoot()
        for isUnreadable in [false, true] {
            for hasFolder in isUnreadable ? [false] : [false, true] {
                let f = try fixture()
                if hasFolder { try makeFolder(f.source.appendingPathComponent("folder")) }
                let item = try f.makeSource()
                if isUnreadable { XCTAssertEqual(chmod(item.path, 0), 0) }
                let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: f.source, rightTabID: UUID(),
                                                        rightRoot: f.target, includeHiddenEntries: true,
                                                        compareFileContents: hasFolder)
                if !isUnreadable { XCTAssertEqual(chmod(f.target.path, 0o555), 0) }
                let result = try await FolderComparisonService().compare(snapshot)
                let plan = hasFolder ? try FolderCopyService().makeUpdatePlan(from: result, direction: .leftToRight)
                    : try FolderCopyService().makePlan(from: result, direction: .leftToRight)
                XCTAssertTrue(plan.files.allSatisfy { $0.destinationFingerprint == nil })
                XCTAssertEqual(plan.files.count, 1)
                XCTAssertEqual(plan.directories.count, hasFolder ? 1 : 0)
                let expected = isUnreadable ? FileManagerError.readFailed(item, EACCES)
                    : .writeFailed(f.target.appendingPathComponent(hasFolder ? "folder" : "item"), EACCES)
                do {
                    _ = try await FolderCopyReceipt.execute(plan, progress: { _ in }, resolveConflict: nil)
                    XCTFail("The copy should have failed")
                } catch { XCTAssertEqual(error.localizedDescription, expected.localizedDescription) }
                XCTAssertEqual(try treeDescription(f.target), [:])
            }
        }
    }

    // MARK: Real archive failures

    func testCreatingAnArchiveNamesTheRealCause() async throws {
        try skipIfRoot()
        for format in ArchiveFormat.allCases {
            for path in ["item", "item/child", nil] {
                let f = try fixture(), item = f.source.appendingPathComponent("item")
                let archive = f.target.appendingPathComponent("new." + format.fileExtension)
                if path == "item/child" {
                    try makeFolder(item)
                    try write("secret", to: item.appendingPathComponent("child"))
                } else { try write("secret", to: item) }
                let expected: FileManagerError
                if let path {
                    expected = .readFailed(f.source.appendingPathComponent(path), EACCES)
                    XCTAssertEqual(chmod(f.source.appendingPathComponent(path).path, 0), 0)
                } else {
                    expected = .writeFailed(archive, EACCES)
                    XCTAssertEqual(chmod(f.target.path, 0o555), 0)
                }
                await assertError(expected) {
                    _ = try await SystemArchiveService().createArchive([item], format: format, destination: archive)
                }
                XCTAssertEqual(try listedNames(atPath: f.target.path), [], "\(format) \(path ?? "target")")
            }
        }
        let f = try fixture(), missing = f.source.appendingPathComponent("missing")
        await assertError(ArchiveServiceError.sourceUnavailable(missing.path)) {
            _ = try await SystemArchiveService().createArchive([missing], format: .zip,
                                                               destination: f.target.appendingPathComponent("new.zip"))
        }
    }

    /// RLIMIT_FSIZE stands in for a full disk.
    func testArchiveWriteErrorKeepsItsCause() async throws {
        for format in ArchiveFormat.allCases {
            try await inKillableProcess(format.rawValue) {
                let f = try fixture(), item = f.source.appendingPathComponent("item")
                let archive = f.target.appendingPathComponent("new." + format.fileExtension)
                try randomData(4 * 1_024 * 1_024).write(to: item)
                signal(SIGXFSZ, SIG_IGN)
                var limit = rlimit()
                XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &limit), 0)
                limit.rlim_cur = 1_024 * 1_024
                XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &limit), 0)
                // 7z compresses into libarchive's temporary file in $TMPDIR first, which hits the limit (#222).
                let failing = format == .sevenZip
                    ? URL(fileURLWithPath: String(cString: try XCTUnwrap(getenv("TMPDIR"))), isDirectory: true) : archive
                await assertError(FileManagerError.writeFailed(failing, EFBIG)) {
                    _ = try await SystemArchiveService().createArchive([item], format: format, destination: archive)
                }
                XCTAssertEqual(try listedNames(atPath: f.target.path), [])
            }
        }
    }

    /// libarchive's 7z writer compresses into an unlinked temporary file in $TMPDIR (#222). Its failure
    /// names that folder, not the archive's destination, which can still be written.
    func testSevenZipTemporaryFileFailureNamesTheTemporaryFolder() async throws {
        try skipIfRoot()
        try await inKillableProcess {
            let f = try fixture(), item = f.source.appendingPathComponent("item")
            try randomData(256 * 1_024).write(to: item)
            let temporary = f.root.appendingPathComponent("tmp")
            try makeFolder(temporary)
            XCTAssertEqual(chmod(temporary.path, 0o555), 0)
            XCTAssertEqual(setenv("TMPDIR", temporary.path, 1), 0)
            let archive = f.target.appendingPathComponent("new.7z")
            await assertError(FileManagerError.writeFailed(temporary, EACCES)) {
                _ = try await SystemArchiveService().createArchive([item], format: .sevenZip, destination: archive)
            }
            XCTAssertEqual(try listedNames(atPath: f.target.path), [])
            // TAR.XZ needs no temporary file there.
            let tarXz = f.target.appendingPathComponent("new.tar.xz")
            _ = try await SystemArchiveService().createArchive([item], format: .tarXz, destination: tarXz)
            XCTAssertEqual(try listedNames(atPath: f.target.path), ["new.tar.xz"])
        }
    }

    func testOpeningAndExtractingAnArchiveNamesTheRealCause() async throws {
        try skipIfRoot()
        let f = try fixture(), item = try f.makeSource()
        let archive = f.root.appendingPathComponent("archive.zip"), output = f.target.appendingPathComponent("output")
        _ = try await SystemArchiveService().createArchive([item], format: .zip, destination: archive)
        let index = try ArchiveIndex.open(archive)

        // A read-only destination.
        XCTAssertEqual(chmod(f.target.path, 0o555), 0)
        await assertError(FileManagerError.writeFailed(f.target, EACCES)) {
            _ = try await SystemArchiveService().extractArchive(archive, to: f.target)
        }
        XCTAssertThrowsError(try ArchiveIndex.extractMemberForViewer(archiveURL: archive, memberPath: "item", into: f.target)) {
            XCTAssertEqual($0.localizedDescription, FileManagerError.writeFailed(f.item, EACCES).localizedDescription)
        }
        XCTAssertEqual(chmod(f.target.path, 0o755), 0)

        // An unreadable archive. Only a really missing or different one has changed.
        XCTAssertEqual(chmod(archive.path, 0), 0)
        let unreadable = FileManagerError.readFailed(archive, EACCES)
        await assertError(unreadable) { _ = try await SystemArchiveService().extractArchive(archive, to: output) }
        await assertError(unreadable) { _ = try ArchiveIndex.open(archive) }
        XCTAssertEqual(chmod(archive.path, 0o600), 0)
        XCTAssertEqual(chmod(f.root.path, 0), 0)
        await assertError(unreadable) { _ = try index.items(in: "") }
        XCTAssertEqual(chmod(f.root.path, 0o755), 0)
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
        XCTAssertEqual(rename(archive.path, f.root.path + "/moved.zip"), 0)
        XCTAssertThrowsError(try index.items(in: "")) { XCTAssertEqual($0 as? ArchiveBrowserError, .sourceChanged) }
        await assertError(ArchiveServiceError.archiveUnavailable(archive.path)) {
            _ = try await SystemArchiveService().extractArchive(archive, to: output)
        }
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    func testNewFolderOfAnArchiveIsNamedWithTheCause() async throws {
        try skipIfRoot()
        let f = try fixture(), item = try f.makeSource(), archive = f.root.appendingPathComponent("archive.zip")
        _ = try await SystemArchiveService().createArchive([item], format: .zip, destination: archive)
        let folder = f.target.appendingPathComponent("new"), nested = folder.appendingPathComponent("a.zip")
        XCTAssertEqual(chmod(f.target.path, 0o555), 0)
        defer { _ = chmod(f.target.path, 0o755) }
        await assertError(FileManagerError.writeFailed(nested, EACCES)) {
            _ = try await SystemArchiveService().createArchive([item], format: .zip, destination: nested)
        }
        await assertError(FileManagerError.writeFailed(folder, EACCES)) {
            _ = try await SystemArchiveService().extractArchive(archive, to: folder)
        }
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    func testExtractedItemThatCannotBePublishedIsNamedWithTheCause() async throws {
        let f = try fixture(), item = try f.makeSource(), archive = f.root.appendingPathComponent("archive.zip")
        _ = try await SystemArchiveService().createArchive([item], format: .zip, destination: archive)
        let service = SystemArchiveService(moveItem: { _, _ in
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            ])
        })
        await assertError(FileManagerError.writeFailed(f.item, EIO)) {
            _ = try await service.extractArchive(archive, to: f.target)
        }
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    /// The app offers another destination after a collision, so no other error may look like one.
    func testOnlyARealFolderCollisionIsReportedDuringExtraction() async throws {
        let f = try fixture(), name = String(repeating: "a", count: 300)
        let volume = try f.target.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        var cases: [([String], any LocalizedError)] = [
            ([name + "/"], FileManagerError.writeFailed(f.target.appendingPathComponent(name), ENAMETOOLONG))
        ]
        if volume.volumeSupportsCaseSensitiveNames == false {
            cases.append((["Folder/", "folder/"], ArchiveServiceError.destinationCollision("folder")))
        }
        for (index, (folders, expected)) in cases.enumerated() {
            let file = f.root.appendingPathComponent("folders\(index).zip")
            let archive = try Archive(url: file, accessMode: .create)
            for folder in folders {
                try archive.addEntry(with: folder, type: .directory, uncompressedSize: Int64(0)) { _, _ in Data() }
            }
            await assertError(expected) { _ = try await SystemArchiveService().extractArchive(file, to: f.target) }
            XCTAssertEqual(try listedNames(atPath: f.target.path), [])
        }
    }

    /// The plan only reads, and it is never executed.
    func testUnreadableDestinationOfASelectionIsNotACollision() async throws {
        try skipIfRoot()
        let f = try fixture(), item = try f.makeSource(), archive = f.root.appendingPathComponent("archive.zip")
        _ = try await SystemArchiveService().createArchive([item], format: .zip, destination: archive)
        XCTAssertEqual(chmod(f.target.path, 0o300), 0)
        defer { _ = chmod(f.target.path, 0o755) }
        await assertError(FileManagerError.checkFailed(f.target, EACCES)) {
            _ = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["item"], destination: f.target)
        }
        XCTAssertEqual(chmod(f.target.path, 0o755), 0)
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    func testDamagedArchiveHasAClearMessage() async throws {
        let error = try await extractionError(of: Data("not an archive".utf8), as: "broken.zip")
        guard case .unreadableArchive(let detail)? = error else { return XCTFail(error?.localizedDescription ?? "no error") }
        XCTAssertFalse(detail.isEmpty)
        assertLocalized({ ArchiveServiceError.unreadableArchive(detail).message(locale: $0) }, [], detail: detail)
    }

    func testTruncatedArchiveNamesItsEntry() async throws {
        let error = try await extractionError(of: try await archiveOfOneItem(.tar).prefix(50_000), as: "truncated.tar")
        guard case .unreadableEntry("item", let detail)? = error else { return XCTFail(error?.localizedDescription ?? "no error") }
        XCTAssertFalse(detail.isEmpty)
    }

    func testEncryptedEntryAsksForPassword() async throws {
        // Sets the bit that marks an encrypted entry, in its local and central header.
        var zip = try await archiveOfOneItem(.zip)
        for (signature, offset) in [([0x50, 0x4B, 0x03, 0x04] as [UInt8], 6), ([0x50, 0x4B, 0x01, 0x02], 8)] {
            let header = try XCTUnwrap(zip.range(of: Data(signature)))
            zip[header.lowerBound + offset] |= 1
        }
        // #193: an encrypted ZIP entry is reported as password-protected, not as an unnamed failure.
        let f = try fixture(), archive = f.root.appendingPathComponent("encrypted.zip")
        try zip.write(to: archive)
        do {
            _ = try await SystemArchiveService().extractArchive(archive, to: f.target.appendingPathComponent("output"))
            XCTFail("encrypted.zip was extracted")
        } catch {
            XCTAssertEqual(error as? ArchiveBrowserError, .passwordRequired, error.localizedDescription)
        }
        XCTAssertEqual(try listedNames(atPath: f.target.path), [])
    }

    private func archiveOfOneItem(_ format: ArchiveFormat) async throws -> Data {
        let f = try fixture(), item = f.source.appendingPathComponent("item")
        let archive = f.root.appendingPathComponent("archive." + format.fileExtension)
        try randomData(100_000).write(to: item)
        _ = try await SystemArchiveService().createArchive([item], format: format, destination: archive)
        return try Data(contentsOf: archive)
    }

    private func extractionError(of data: Data, as name: String) async throws -> ArchiveServiceError? {
        let f = try fixture(), archive = f.root.appendingPathComponent(name)
        try data.write(to: archive)
        do {
            _ = try await SystemArchiveService().extractArchive(archive, to: f.target.appendingPathComponent("output"))
            XCTFail("\(name) was extracted")
            return nil
        } catch {
            XCTAssertEqual(try listedNames(atPath: f.target.path), [], name)
            XCTAssertTrue(error is ArchiveServiceError, "\(name): \(error)")
            return error as? ArchiveServiceError
        }
    }

    func testWriterKeepsTheCodeOfAFailedWrite() throws {
        let f = try fixture(), file = try f.makeSource()
        let descriptor = open(file.path, O_RDONLY)
        defer { close(descriptor) }
        let writer = try XCTUnwrap(rc_archive_writer_open_fd(descriptor, 1))
        defer { rc_archive_writer_close(writer) }
        XCTAssertEqual(rc_archive_writer_errno(writer), 0)
        _ = rc_archive_writer_add_header(writer, "item", 0, 0, 0o600, 0, 0)
        XCTAssertNotEqual(rc_archive_writer_finish(writer), 0)
        XCTAssertEqual(rc_archive_writer_errno(writer), EBADF)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
    }

    // MARK: Both languages

    func testSystemReasonsAreLocalizedAndKeepTheSystemText() {
        for code in [EACCES, EPERM, EROFS, ENOSPC, EDQUOT, EFBIG, EIO, ENXIO, ENODEV, ENOTSUP, ENOENT, EEXIST, ELOOP, EINVAL] {
            assertLocalized({ FileManagerError.reason(code, locale: $0) }, [], detail: String(cString: strerror(code)))
        }
        XCTAssertEqual(FileManagerError.reason(EACCES, locale: Locale(identifier: "cs")),
                       "nemáte potřebná oprávnění (Permission denied)")
        XCTAssertNotEqual(FileManagerError.reason(ENOSPC), FileManagerError.reason(EIO))
    }

    func testFileAndFolderErrorsAreLocalized() {
        let item = URL(exactPath: "/xy/123"), detail = String(cString: strerror(EIO))
        for error in [FileManagerError.copyFailed(item, EIO), .readFailed(item, EIO), .writeFailed(item, EIO),
                      .moveFailed(item, EIO), .checkFailed(item, EIO)] {
            assertLocalized({ error.message(locale: $0) }, [item.path], detail: detail)
        }
        for error in [FileManagerError.notDirectory(item), .sourceMissing(item), .unsafeDestination(item), .copyIncomplete(item),
                      .unsupportedItem(item), .rollbackFailed(item), .rollbackItemMissing(item)] {
            assertLocalized({ error.message(locale: $0) }, [item.path])
        }
        for error in [FileManagerError.destinationExists(item), .copySourceChanged(item), .itemChangedSinceOperation(item)] {
            assertLocalized({ error.message(locale: $0) }, ["123"])
        }
        assertLocalized({ FolderCopyError.copyFailed(item, EIO).message(locale: $0) }, [item.path], detail: detail)
        assertLocalized({ FileQuarantineError.failed(path: item.path, code: EIO).message(locale: $0) }, [item.path], detail: detail)
        for error in [FileQuarantineError.different(path: item.path), .unsupported(path: item.path), .reservedName(item.path)] {
            assertLocalized({ error.message(locale: $0) }, [item.path])
        }
        assertLocalized({ FileQuarantineError.unavailable(nil).message(locale: $0) }, [])
        assertLocalized({ FileQuarantineError.unavailable("999").message(locale: $0) }, ["999"])
    }

    func testEveryArchiveErrorIsLocalized() {
        let path = "/xy/123", detail = "Technical detail"
        let service: [ArchiveServiceError] = [
            .unsupportedFormat(.zip), .unsupportedExtension(path), .executableUnavailable(path), .invalidDestination,
            .archiveEntryEscapesDestination(path), .archiveContainsLink(path), .archiveLinkEscapesDestination(path),
            .destinationCollision(path),
            .cleanupFailed(URL(exactPath: path)), .rollbackFailed(URL(exactPath: path)), .cancelled, .sourceUnavailable(path),
            .sourceItemChanged(path), .unsupportedSource(path), .invalidSourceName(path), .writerUnavailable,
            .entryNotArchived(path, detail), .archiveNotCreated(path, detail), .temporaryArchiveMissing,
            .archiveUnavailable(path), .archiveChanged, .unreadableArchive(detail), .unreadableEntry(path, detail),
            .entrySizeMismatch(path), .stagingUnreadable, .unexpectedStagingPath
        ]
        // A new case does not compile here until it is added, also above.
        for error in service {
            var arguments = [path], suffix = ""
            switch error {
            case .unsupportedFormat: arguments = [".zip"]
            case .invalidDestination, .cancelled, .writerUnavailable, .temporaryArchiveMissing, .archiveChanged,
                 .stagingUnreadable, .unexpectedStagingPath: arguments = []
            case .unreadableArchive: (arguments, suffix) = ([], detail)
            case .entryNotArchived, .archiveNotCreated, .unreadableEntry: suffix = detail
            case .unsupportedExtension, .executableUnavailable, .archiveEntryEscapesDestination, .archiveContainsLink,
                 .archiveLinkEscapesDestination, .destinationCollision, .cleanupFailed, .rollbackFailed, .sourceUnavailable, .sourceItemChanged,
                 .unsupportedSource, .invalidSourceName, .archiveUnavailable, .entrySizeMismatch: break
            case .processFailed: XCTFail("Only tests use this case")
            }
            assertLocalized({ error.message(locale: $0) }, arguments, detail: suffix)
            XCTAssertEqual(error.errorDescription, error.message())
        }
        for error in [ArchiveServiceError.unreadableArchive(""), .unreadableEntry(path, "")] {
            XCTAssertFalse(error.message().contains("("), error.message())
        }

        let browser: [ArchiveBrowserError] = [
            .notRegularFile, .invalidArchive, .unsupportedCompression, .decoderMemoryLimit, .readerUnavailable,
            .undecodableEntry, .unsafeEntry(path), .duplicateEntry(path), .unsupportedEntry(path), .tooManyEntries,
            .pathDataLimit, .pathTooDeep(path), .pathTooLong(path), .archiveTooLarge, .expandedDataLimit, .sourceChanged,
            .cancelled, .copySelection, .copyLimits, .insufficientSpace, .expansionConfirmationRequired(1),
            .destinationChanged, .destinationCollision(path), .copyFailed(path), .rollbackFailed(path),
            .passwordRequired, .incorrectPassword, .encryptionUnsupported
        ]
        for error in browser {
            var arguments: [String] = []
            switch error {
            case .unsafeEntry, .duplicateEntry, .unsupportedEntry, .pathTooDeep, .pathTooLong, .destinationCollision,
                 .copyFailed, .rollbackFailed: arguments = [path]
            case .notRegularFile, .invalidArchive, .unsupportedCompression, .decoderMemoryLimit, .readerUnavailable,
                 .undecodableEntry, .tooManyEntries, .pathDataLimit, .archiveTooLarge, .expandedDataLimit, .sourceChanged,
                 .cancelled, .copySelection, .copyLimits, .insufficientSpace, .expansionConfirmationRequired,
                 .destinationChanged, .passwordRequired, .incorrectPassword, .encryptionUnsupported: break
            }
            assertLocalized({ error.message(locale: $0) }, arguments)
            XCTAssertEqual(error.errorDescription, error.message())
        }
    }

    // MARK: Helpers

    /// It is set in the progress callback, and the copy waits for that.
    private final class LockedFolder: @unchecked Sendable { var url: URL? }

    private struct Injected: LocalizedError { var errorDescription: String? { "Injected" } }

    private func skipIfRoot() throws {
        try XCTSkipIf(geteuid() == 0, "root can read and write without permission")
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }

    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    private func fixture() throws -> Fixture {
        let f = Fixture(root: FileDropPlanner.physicalSystemAliasURL(
            fixtureParent.appendingPathComponent("RCOperationError-\(UUID())")))
        // It also restores permissions, even after a failure.
        addTeardownBlock { removeFixture(f.root) }
        for folder in [f.root, f.source, f.target, f.trash] { try makeFolder(folder) }
        return f
    }

    /// `standardizedFileURL` removes the "/private" that the fixture starts with. Both lead to the same item.
    private func unified(_ text: String) -> String { text.replacingOccurrences(of: "/private/var/", with: "/var/") }

    private func assertSameText(_ text: String?, _ expected: String, file: StaticString, line: UInt) {
        XCTAssertEqual(text.map(unified), unified(expected), file: file, line: line)
    }

    private func assertFailure(_ failure: LocalCopyExecutionFailure?, _ expected: FileManagerError,
                               file: StaticString = #filePath, line: UInt = #line) {
        // This compares the kind of the error, its whole path and its code.
        assertSameText(failure?.localizedDescription, expected.localizedDescription, file: file, line: line)
        XCTAssertEqual(failure?.disposition, .clean, file: file, line: line)
        XCTAssertEqual(failure?.affectedPaths, [], file: file, line: line)
        XCTAssertEqual(failure?.wasCancellation, false, file: file, line: line)
    }

    private func assertThrows(_ expected: FileManagerError, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            assertSameText($0.localizedDescription, expected.localizedDescription, file: file, line: line)
        }
    }

    private func assertError(_ expected: any LocalizedError, file: StaticString = #filePath, line: UInt = #line,
                             _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch { assertSameText(error.localizedDescription, expected.localizedDescription, file: file, line: line) }
    }

    /// Both languages have their own complete text. Only the arguments and the detail are the same.
    private func assertLocalized(_ message: (Locale) -> String, _ arguments: [String], detail: String = "",
                                 file: StaticString = #filePath, line: UInt = #line) {
        let texts = ["cs", "en"].map { language -> Set<String> in
            var text = message(Locale(identifier: language))
            if !detail.isEmpty {
                XCTAssertTrue(text.hasSuffix("(\(detail))"), text, file: file, line: line)
                text = text.replacingOccurrences(of: "(\(detail))", with: "")
            }
            for argument in arguments {
                XCTAssertTrue(text.contains(argument), "\(argument) is missing: \(text)", file: file, line: line)
                text = text.replacingOccurrences(of: argument, with: "")
            }
            XCTAssertNil(text.range(of: #"%|\w\.\w|^\s*$"#, options: .regularExpression), text, file: file, line: line)
            return Set(text.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count > 2 })
        }
        // These words are really the same in both languages.
        let common = texts[0].intersection(texts[1]).subtracting(["limit", "disk", "gib", "mib", "link", "hard", "apfs", "mac", "extended", "zip"])
        XCTAssertEqual(common, [], "\(texts)", file: file, line: line)
    }

    /// `operations` is the only way to run a copy here. Its Trash is a folder of this fixture.
    @MainActor
    private struct Fixture {
        let root: URL
        var source: URL { root.appendingPathComponent("source") }
        var target: URL { root.appendingPathComponent("target") }
        var trash: URL { root.appendingPathComponent("test-trash") }
        var item: URL { target.appendingPathComponent("item") }

        func makeSource() throws -> URL {
            let item = source.appendingPathComponent("item")
            try Data("new".utf8).write(to: item)
            return item
        }

        /// With `losesTrash`, it does not say where an item went, and nothing is moved.
        func operations(_ calls: FileOperationCalls = FileOperationCalls(), losesTrash: Bool = false,
                        history: OperationHistory? = nil, fault: FileOperationFault? = nil) -> SafeFileOperations {
            let trash = trash
            var calls = calls
            calls.trash = { item in
                if losesTrash { return nil }
                let trashed = trash.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: item, to: trashed)
                return trashed
            }
            return SafeFileOperations(history: history ?? OperationHistory(), copyFault: fault, calls: calls)
        }

        /// F5 uses the identity-bound call. Every collision is replaced.
        func copy(_ sources: [URL], to target: URL? = nil, isBound: Bool = true, calls: FileOperationCalls = FileOperationCalls(),
                  losesTrash: Bool = false, progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in },
                  fault: FileOperationFault? = nil) async -> LocalCopyExecutionFailure? {
            await failure {
                let target = target ?? self.target, operations = operations(calls, losesTrash: losesTrash, fault: fault)
                guard isBound else {
                    return try await operations.copyAsync(sources, to: target, progress: progress,
                                                          resolveConflict: { _, _ in .init(choice: .replace) })
                }
                return try await operations.copyAsync(
                    sources, to: target, expectedSourceIdentities: sources.map { try .capture(at: $0) },
                    expectedTargetIdentity: .capture(at: target), progress: progress,
                    resolveConflict: { _, _ in .init(choice: .replace) })
            }
        }

        func copyMarked(_ sources: [URL], calls: FileOperationCalls) async -> LocalCopyExecutionFailure? {
            await failure {
                try await operations(calls).copyAsync(
                    sources, to: target, quarantine: FileQuarantine(value: Data("0083;00000000;RangeCommanderTests;".utf8)),
                    expectedSourceIdentities: nil, expectedTargetIdentity: .capture(at: target),
                    progress: { _ in }, resolveConflict: nil)
            }
        }

        private func failure(_ copy: () async throws -> [CopyItemResult]) async -> LocalCopyExecutionFailure? {
            do {
                let results = try await copy()
                XCTFail("The copy should have failed, but it returned \(results)")
            } catch let failure as LocalCopyExecutionFailure {
                return failure
            } catch { XCTFail("\(error)") }
            return nil
        }
    }
}
