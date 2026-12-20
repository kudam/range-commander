import Darwin
import Foundation
import XCTest
import ZIPFoundation
@testable import RangeCommander

private let quarantineName = "com.apple.quarantine"
private let quarantineValue = testQuarantineValue

/// Only raw attributes of disposable files. Nothing here runs an extracted file, uses the real Trash
/// (see `MarkedCopy`), or calls the native quarantine API, which may write to the user's database.
@MainActor
final class FileQuarantineTests: XCTestCase {
    func testWholeExtractionMarksEveryItemBeforePublication() async throws {
        for format in ["zip", "tar", "tar.gz", "tar.xz", "7z"] {
            let root = try base(), archive = try makeArchive(in: root, format: format)
            try setQuarantine(quarantineValue, at: archive)
            let out = root.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            try Data("existing".utf8).write(to: out.appendingPathComponent("existing"))
            let published = PublishedItems()
            let service = SystemArchiveService(moveItem: { source, target in
                published.record(try unmarkedItems(below: source), moving: target.lastPathComponent)
                try FileManager.default.moveItem(at: source, to: target)
                published.record(try unmarkedItems(below: target), moving: target.lastPathComponent)
            })
            _ = try await service.extractArchive(archive, to: out)
            XCTAssertEqual(published.names, ["Test.app", "empty", "empty.txt", "implicit", "readonly.txt"], format)
            XCTAssertEqual(published.unmarked, [], "\(format): published without quarantine")
            XCTAssertNil(try quarantine(at: out), "\(format): an existing folder changed")
            XCTAssertNil(try quarantine(at: out.appendingPathComponent("existing")), format)
            XCTAssertEqual(access(out.appendingPathComponent("Test.app/Contents/MacOS/tool").path, X_OK), 0, format)
        }
    }

    /// #196: loose items go into a new folder, which is marked like them before it appears.
    func testOwnFolderExtractionMarksTheFolderAndEverythingInItBeforePublication() async throws {
        for format in ["zip", "tar.xz", "7z"] {
            let root = try base(), archive = try makeArchive(in: root, format: format)
            try setQuarantine(quarantineValue, at: archive)
            let out = root.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let published = PublishedItems()
            let service = SystemArchiveService(moveItem: { source, target in
                published.record(try unmarkedItems(below: source), moving: target.lastPathComponent)
                try FileManager.default.moveItem(at: source, to: target)
                published.record(try unmarkedItems(below: target), moving: target.lastPathComponent)
            })
            _ = try await service.extractArchive(archive, to: out, layout: .ownFolder, progress: nil)
            XCTAssertEqual(published.names, ["archive"], format)
            XCTAssertEqual(published.unmarked, [], "\(format): published without quarantine")
            XCTAssertEqual(try listedNames(in: out), ["archive"], format)
            XCTAssertEqual(try listedNames(in: out.appendingPathComponent("archive")),
                           ["Test.app", "empty", "empty.txt", "implicit", "readonly.txt"], format)
            XCTAssertNil(try quarantine(at: out), "\(format): an existing folder changed")
        }
    }

    /// The fixture of RAR 4 also contains a link, so it can only be extracted as a selection.
    func testRARFormats() async throws {
        for (name, extractsAll) in [("libarchive-rar4.rar", false), ("libarchive-rar5-stored.rar", true)] {
            let root = try base(), archive = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture(name), to: archive)
            try setQuarantine(quarantineValue, at: archive)
            let selected = root.appendingPathComponent("selected")
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            let path = try XCTUnwrap(firstFile(in: ArchiveIndex.open(archive)))
            try await select([path], from: archive, to: selected)
            XCTAssertEqual(try unmarkedItems(below: selected, includingRoot: false), [], name)
            XCTAssertNotEqual(try listedNames(in: selected), [], name)
            guard extractsAll else { continue }
            let all = root.appendingPathComponent("all")
            _ = try await SystemArchiveService().extractArchive(archive, to: all)
            XCTAssertNotEqual(try listedNames(in: all), [], name)
            XCTAssertEqual(try unmarkedItems(below: all, includingRoot: false), [], name)
        }
    }

    /// The final name may never show an item that has no quarantine yet.
    func testSelectionIsMarkedBeforeItAppears() async throws {
        for format in ["zip", "tar", "tar.gz", "tar.xz", "7z"] {
            let root = try base(), archive = try makeArchive(in: root, format: format)
            try setQuarantine(quarantineValue, at: archive)
            let out = root.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let published = PublishedItems()
            let names = ["Test.app/Contents/MacOS/tool", "empty.txt", "implicit/deep/file", "readonly.txt"]
            try await select(names, from: archive, to: out) {
                for name in visibleNames(out) {
                    published.record((try? unmarkedItems(below: out.appendingPathComponent(name))) ?? ["unreadable"],
                                     moving: name)
                }
            }
            XCTAssertEqual(visibleNames(out), ["Test.app", "empty.txt", "implicit", "readonly.txt"], format)
            XCTAssertEqual(published.unmarked, [], "\(format): visible without quarantine")
            XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [], "\(format): final state")
            XCTAssertNil(try quarantine(at: out), format)
        }
    }

    func testSelectedFilesAreMarkedAndUndoRemovesThem() async throws {
        let root = try base(), archive = try makeArchive(in: root, format: "zip")
        try setQuarantine(quarantineValue, at: archive)
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let index = try ArchiveIndex.open(archive)
        let items = try index.items(in: "").filter { $0.kind == .file }
        let history = try await ArchiveSelectionTestSupport.extract(items, of: index, to: out)
        XCTAssertEqual(visibleNames(out), ["empty.txt", "readonly.txt"])
        XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [])
        try history.undo()
        XCTAssertEqual(visibleNames(out), [])
    }

    /// Guards existing behaviour: it passes without the fix too.
    func testArchiveWithoutQuarantineAddsNone() async throws {
        let root = try base(), archive = try makeArchive(in: root, format: "tar")
        let marked = root.appendingPathComponent("marked.tar")
        try FileManager.default.copyItem(at: archive, to: marked)
        try setQuarantine(quarantineValue, at: marked)
        var trees: [[String: String]] = []
        for (source, name) in [(archive, "plain"), (marked, "marked-out")] {
            let out = root.appendingPathComponent(name)
            _ = try await SystemArchiveService().extractArchive(source, to: out)
            if source == archive {
                for item in try allItems(below: out) { XCTAssertNil(try quarantine(at: item), item.path) }
            }
            trees.append(try Dictionary(uniqueKeysWithValues: allItems(below: out).map { item in
                var info = stat()
                guard lstat(item.path, &info) == 0 else { throw POSIXError(.EIO) }
                let path = String(item.path.dropFirst(out.path.count))
                // The extraction root and folders that the archive does not list get the current time,
                // so only their mode is compared. Every time the archive stores is compared exactly.
                let unlisted = info.st_mode & S_IFMT == S_IFDIR && (path.isEmpty || path.hasPrefix("/implicit"))
                let time = unlisted ? 0 : info.st_mtimespec.tv_sec
                return (path, "\(info.st_mode) \(time)")
            }))
        }
        XCTAssertEqual(trees[0], trees[1], "Quarantine changed permissions or times")
        XCTAssertTrue(trees[0]["/Test.app"]?.hasSuffix(" 1000000000") == true, trees[0]["/Test.app"] ?? "missing")
    }

    func testFailedMarkStopsExtractionAndCleansUp() async throws {
        let root = try base(), archive = try makeArchive(in: root, format: "zip")
        try setQuarantine(quarantineValue, at: archive)
        let cases: [(String, FileQuarantine.Calls)] = [
            ("EIO", .init(write: { _, _ in EIO })), ("ENOSPC", .init(write: { _, _ in ENOSPC })),
            ("ENOTSUP, supported", .init(write: { _, _ in ENOTSUP }, storage: { _ in .supported })),
            ("ENOTSUP, attribute files", .init(write: { _, _ in ENOTSUP }, storage: { _ in .attributeFiles })),
            ("EPERM, no native attributes", .init(write: { _, _ in EPERM }, storage: { _ in .unknown })),
            ("lost write", .init(write: { _, _ in 0 })),
            ("unreadable archive", .init(read: { _ in (Data(), EIO) })),
            ("unreadable archive, supported ENOTSUP", .init(read: { _ in (Data(), ENOTSUP) }, storage: { _ in .supported }))
        ]
        for (name, calls) in cases {
            let out = root.appendingPathComponent("out")
            do {
                _ = try await SystemArchiveService(quarantineCalls: calls).extractArchive(archive, to: out)
                XCTFail("\(name): extraction succeeded")
            } catch {
                XCTAssertTrue(error is FileQuarantineError, "\(name): \(error)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "\(name): left something behind")

            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let index = try ArchiveIndex.open(archive)
            let history = OperationHistory()
            do {
                try await ArchiveSelectionTestSupport.extract(index.items(in: "").filter { $0.kind == .file }, of: index, to: out,
                                                              history: history, quarantineCalls: calls)
                XCTFail("\(name): selected extraction succeeded")
            } catch {
                XCTAssertTrue(error is FileQuarantineError, "\(name): \(error)")
            }
            XCTAssertEqual(try listedNames(in: out), [], name)
            XCTAssertFalse(history.canUndo, name)
            XCTAssertEqual(removeEmptyFolder(out.path), 0)
        }
    }

    /// Only a volume that cannot store attributes at all may continue without quarantine.
    func testVolumeWithoutAttributesContinues() async throws {
        let root = try base(), archive = try makeArchive(in: root, format: "zip")
        try setQuarantine(quarantineValue, at: archive)
        let out = root.appendingPathComponent("out")
        let calls = FileQuarantine.Calls(write: { _, _ in ENOTSUP }, storage: { _ in .unknown })
        _ = try await SystemArchiveService(quarantineCalls: calls).extractArchive(archive, to: out)
        XCTAssertEqual(visibleNames(out), ["Test.app", "empty", "empty.txt", "implicit", "readonly.txt"])
        for item in try allItems(below: out) { XCTAssertNil(try quarantine(at: item), item.path) }
    }

    func testQuarantineChangedDuringExtractionStopsIt() async throws {
        let other = Data("0000;1;Other;".utf8)
        for (before, after) in [(quarantineValue, other), (quarantineValue, nil), (nil, quarantineValue)] as [(Data?, Data?)] {
            let root = try base(), archive = try makeArchive(in: root, format: "tar"), once = OnceFlag()
            if let before { try setQuarantine(before, at: archive) }
            let out = root.appendingPathComponent("out")
            do {
                _ = try await SystemArchiveService().extractArchive(archive, to: out) { progress in
                    guard progress.completedBytes != nil, once.claim() else { return }
                    if let after { try? setQuarantine(after, at: archive) }
                    else { removexattr(archive.path, quarantineName, XATTR_NOFOLLOW) }
                }
                XCTFail("Extraction succeeded")
            } catch {
                XCTAssertEqual(error as? ArchiveBrowserError, .sourceChanged)
            }
            XCTAssertTrue(once.isClaimed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }

    func testArchiveContentsCannotChangeQuarantine() async throws {
        for names in hostileOrders + [[]] {
            let root = try base(), out = root.appendingPathComponent("out")
            let archive = try names.isEmpty ? makeAttributeArchive(in: root) : makeHostileArchive(in: root, names: names)
            try setQuarantine(quarantineValue, at: archive)
            _ = try await SystemArchiveService().extractArchive(archive, to: out)
            // Existing behaviour: FileManager does not list "._name", so it is never published.
            XCTAssertEqual(try listedNames(in: out), ["item"], "\(names)")
            XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [], "\(names)")
        }
    }

    func testFailedCheckAfterAMoveCoversNestedItemsAndRollsBack() async throws {
        let root = try base(), archive = try makeArchive(in: root, format: "tar"), out = root.appendingPathComponent("out")
        try setQuarantine(quarantineValue, at: archive)
        let service = SystemArchiveService(moveItem: { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            removexattr(target.appendingPathComponent("Contents/MacOS/tool").path, quarantineName, XATTR_NOFOLLOW)
        })
        let error = await failure { _ = try await service.extractArchive(archive, to: out) }
        XCTAssertEqual(error as? FileQuarantineError, .failed(path: "Test.app/Contents/MacOS/tool", code: ENOATTR))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    /// The rollback moves items back to the hidden folder, and everything there is then removed.
    func testRollbackNeverRemovesForeignItems() async throws {
        for (moved, path) in [("readonly.txt", "readonly.txt"), ("empty.txt", "empty.txt"),
                              ("Test.app", "Test.app/Contents/saved"), ("Test.app", "Test.app/Contents/MacOS/tool")] {
            let root = try base(), archive = try makeArchive(in: root, format: "tar"), out = root.appendingPathComponent("out")
            try setQuarantine(quarantineValue, at: archive)
            let service = SystemArchiveService(moveItem: { source, target in
                // Another app only saves a file in the folder, and a later item cannot be moved.
                if path.hasSuffix("saved"), target.lastPathComponent == "readonly.txt" { throw POSIXError(.EIO) }
                try FileManager.default.moveItem(at: source, to: target)
                guard target.lastPathComponent == moved, target.deletingLastPathComponent().path == out.path else { return }
                replaceFile(at: out.appendingPathComponent(path), with: "foreign", temporary: root)
                if path.hasSuffix("saved") { return }
                if moved == "Test.app" { removexattr(target.path, quarantineName, XATTR_NOFOLLOW) }
            })
            let error = await failure { _ = try await service.extractArchive(archive, to: out) }
            XCTAssertEqual(try? String(contentsOf: out.appendingPathComponent(path), encoding: .utf8), "foreign", path)
            guard case .rollbackFailed(let url) = error as? ArchiveServiceError else {
                XCTFail("\(path): \(String(describing: error))")
                continue
            }
            XCTAssertEqual(url.path, out.appendingPathComponent(moved).path)
            XCTAssertFalse(visibleNames(out).contains("implicit"), path)
        }
    }

    /// Links that another app puts in the hidden folder must not lead the mark outside.
    func testItemOutsideTheDestinationIsNeverMarked() async throws {
        for isSymbolic in [true, false] {
            let root = try base(), archive = try makeArchive(in: root, format: "tar"), out = root.appendingPathComponent("out")
            let outside = root.appendingPathComponent("outside"), once = OnceFlag()
            try Data("outside".utf8).write(to: outside)
            try setQuarantine(quarantineValue, at: archive)
            var calls = FileQuarantine.Calls()
            let write = calls.write
            calls.write = { descriptor, value in
                if once.claim(), let stage = try? listedNames(in: out).first {
                    let file = out.appendingPathComponent(stage + "/readonly.txt").path
                    unlink(file)
                    XCTAssertEqual(isSymbolic ? symlink(outside.path, file) : link(outside.path, file), 0)
                }
                return write(descriptor, value)
            }
            let error = await failure { _ = try await SystemArchiveService(quarantineCalls: calls).extractArchive(archive, to: out) }
            XCTAssertNotNil(error)
            XCTAssertNil(try quarantine(at: outside), "symbolic: \(isSymbolic)")
            XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }

    /// APFS treats both forms as one folder. Only a volume that keeps two could show a missing mark.
    func testBothUnicodeFormsOfAFolderAreMarked() async throws {
        let root = try base(), out = root.appendingPathComponent("out")
        let archive = try makeUnicodeArchive(in: root)
        _ = try await SystemArchiveService().extractArchive(archive, to: out)
        XCTAssertEqual(try allItems(below: out).filter { $0.lastPathComponent.hasSuffix(".txt") }.count, 2)
        XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [])
    }

    // MARK: Names that exFAT and FAT cannot mark

    func testReservedNamesAreRefusedBeforeTheyAreCreated() async throws {
        let files = FileQuarantine.Calls(storage: { _ in .attributeFiles })
        for names in reservedNames {
            let root = try base(), out = root.appendingPathComponent("out")
            let archive = try makeHostileArchive(in: root, names: names)
            // Without quarantine nothing changes.
            _ = try await SystemArchiveService(quarantineCalls: files).extractArchive(archive, to: out)
            try setQuarantine(quarantineValue, at: archive)
            let all = root.appendingPathComponent("all"), target = root.appendingPathComponent("target"), staged = NameLog()
            let service = SystemArchiveService(removeItem: { item in
                staged.add(try allItems(below: item).map(\.lastPathComponent))
                try FileManager.default.removeItem(at: item)
            }, quarantineCalls: files)
            let error = await failure { _ = try await service.extractArchive(archive, to: all) }
            assertReserved(error, names)
            XCTAssertFalse(staged.names.isEmpty)
            XCTAssertEqual(staged.names.filter { $0.hasPrefix("._") }, [], "\(names): it was created")
            XCTAssertFalse(FileManager.default.fileExists(atPath: all.path), "\(names)")

            // The selection is prepared on another volume, so only the destination has this limit.
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let onlyTarget = FileQuarantine.Calls(storage: { path(of: $0).hasPrefix(physicalPath(target)) ? .attributeFiles : .supported })
            let changes = NameLog(), index = try ArchiveIndex.open(archive)
            let selection = await failure {
                try await self.select(try self.paths(in: index), from: archive, to: target, calls: onlyTarget) {
                    changes.add((try? listedNames(in: target)) ?? ["unreadable"])
                }
            }
            assertReserved(selection, names)
            XCTAssertEqual(changes.names + (try listedNames(in: target)), [], "\(names): the destination changed")
        }
    }

    /// The Finder and `tar` make such archives. They hold the attributes of a file in "._name".
    func testMacArchivesWithAttributesCanBeExtracted() async throws {
        for format in macFormats {
            for storage in [FileQuarantine.Storage.attributeFiles, .supported] {
                let root = try base()
                try await verifyMacArchive(format, from: root, in: root, calls: FileQuarantine.Calls(storage: { _ in storage }))
            }
        }
    }

    func testAccentedNamesAreMarked() async throws {
        let root = try base()
        try await verifyAccentedNames(from: root, in: root)
    }

    // MARK: Selection and panel download

    func testCopyIsMarkedBeforeItAppearsAndUndone() async throws {
        for kind in MarkedCopy.Kind.allCases {
            for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                for unsupported in [false, true] {
                    try await verifyMarkedCopy(in: try base(), kind, choice, unsupported: unsupported)
                }
            }
        }
    }

    func testCopyThatCannotBeMarkedChangesNothing() async throws {
        let cases: [(String, FileQuarantine.Calls)] = [
            ("EIO", .init(write: { _, _ in EIO })),
            ("ENOTSUP, supported", .init(write: { _, _ in ENOTSUP }, storage: { _ in .supported })),
            ("ENOTSUP, attribute files", .init(write: { _, _ in ENOTSUP }, storage: { _ in .attributeFiles })),
            ("lost write", .init(write: { _, _ in 0 }))
        ]
        for (name, calls) in cases {
            for kind in MarkedCopy.Kind.allCases {
                for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                    let copy = try MarkedCopy(in: base(), kind, choice, calls: calls)
                    let failure = await copy.run()
                    XCTAssertEqual(failure?.message.isEmpty, false, name)
                    copy.assertUnchanged(failure, "\(name) \(kind) \(String(describing: choice))")
                    XCTAssertEqual(copy.watch.seen, [], name)
                }
            }
        }
        for kind in MarkedCopy.Kind.allCases {
            let copy = try MarkedCopy(in: base(), kind, nil, calls: .init(write: { _, _ in ENOTSUP }, storage: { _ in .unknown }))
            let failure = await copy.run()
            XCTAssertNil(failure, "A volume without attributes: \(failure?.localizedDescription ?? "")")
        }
    }

    func testCancellationAndErrorsChangeNothing() async throws {
        for kind in MarkedCopy.Kind.allCases {
            for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                for unsupported in [false, true] {
                    let last = unsupported ? "publishPlaced" : (choice == .replace ? "exchangePublished" : "renamePublished")
                    for (point, cancels) in [("afterCopyData", false), ("stagingPrepared", true), (last, false)]
                        + (unsupported ? [("publishStarting", true), ("publishStarting", false)] : []) {
                        // After a real swap, only Undo or the rollback below may exchange the items again.
                        if point == "exchangePublished" { continue }
                        let copy = try MarkedCopy(in: base(), kind, choice, unsupported: unsupported), once = OnceFlag()
                        copy.fault = { event, _, _ in
                            guard event == point, once.claim() else { return }
                            guard cancels else { throw POSIXError(.EIO) }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                        let failure = await copy.run()
                        let description = "\(kind) \(String(describing: choice)) \(unsupported) \(point)"
                        XCTAssertTrue(once.isClaimed, description)
                        XCTAssertEqual(failure?.wasCancellation, cancels, description)
                        copy.assertUnchanged(failure, description)
                    }
                }
            }
        }
    }

    /// The last check finds a lost mark after publication. The copy is removed and an original returns.
    func testFailedLastCheckRollsBack() async throws {
        for kind in MarkedCopy.Kind.allCases {
            for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                for unsupported in [false, true] {
                    let copy = try MarkedCopy(in: base(), kind, choice, unsupported: unsupported), once = OnceFlag()
                    let item = copy.lastItem
                    copy.onPublished = { if once.claim() { removexattr(item.path, quarantineName, XATTR_NOFOLLOW) } }
                    let failure = await copy.run()
                    let description = "\(kind) \(String(describing: choice)) \(unsupported)"
                    XCTAssertTrue(once.isClaimed, description)
                    copy.assertUnchanged(failure, description)
                }
            }
        }
    }

    func testForeignItemIsNeverReplacedOrMarked() async throws {
        for kind in MarkedCopy.Kind.allCases {
            for choice in [nil, .keepBoth] as [CopyConflictChoice?] {
                for unsupported in [false, true] {
                    // Just before publication.
                    let copy = try MarkedCopy(in: base(), kind, choice, unsupported: unsupported)
                    let destination = copy.destination, root = copy.root
                    copy.beforePublication = { replaceFile(at: destination, with: "foreign", temporary: root) }
                    let failure = await copy.run()
                    let description = "\(kind) \(String(describing: choice)) \(unsupported)"
                    XCTAssertEqual(failure?.message, FileManagerError.destinationExists(destination).localizedDescription, description)
                    XCTAssertEqual(failure?.disposition, .clean, description)
                    copy.assertForeign(at: destination, description)
                    XCTAssertEqual(copy.hidden, [], description)

                    // Just after publication. The folder cannot be replaced by a file, so one is saved in it.
                    let other = try MarkedCopy(in: base(), kind, choice, unsupported: unsupported), otherRoot = other.root
                    let foreign = kind == .folder ? other.destination.appendingPathComponent("saved") : other.destination
                    other.onPublished = {
                        replaceFile(at: foreign, with: "foreign", temporary: otherRoot)
                    }
                    let uncertain = await other.run()
                    XCTAssertNotNil(uncertain, description)
                    XCTAssertNotEqual(uncertain?.disposition, .clean, description)
                    XCTAssertTrue(uncertain?.affectedPaths.contains { physicalPath($0) == physicalPath(other.destination) } == true,
                                  "\(description): \(uncertain?.localizedDescription ?? "")")
                    other.assertForeign(at: foreign, description)
                }
            }
        }
        // Replace keeps both the foreign item and the original, and says where they are.
        let copy = try MarkedCopy(in: base(), .file, .replace)
        let destination = copy.destination, root = copy.root
        copy.onPublished = { replaceFile(at: destination, with: "foreign", temporary: root) }
        let failure = await copy.run()
        XCTAssertEqual(failure?.disposition, .rollbackFailed, failure?.localizedDescription ?? "no error")
        copy.assertForeign(at: destination, "replace")
        XCTAssertTrue(failure?.affectedPaths.contains { (try? String(contentsOf: $0, encoding: .utf8)) == "original" } == true,
                      failure?.localizedDescription ?? "")
    }

    func testReplacedStagedFolderIsRefusedAndNothingOutsideIsMarked() async throws {
        for isSymbolic in [true, false] {
            let copy = try MarkedCopy(in: base(), .folder, nil)
            let outside = copy.root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            copy.fault = { event, _, staged in
                guard event == "afterCopyData" else { return }
                let folder = staged.appendingPathComponent("empty folder").path
                XCTAssertEqual(removeEmptyFolder(folder), 0)
                XCTAssertEqual(isSymbolic ? symlink(outside.path, folder) : rename(outside.path, folder), 0)
            }
            let failure = await copy.run()
            XCTAssertEqual(failure?.disposition, .partialUncertain, failure?.localizedDescription ?? "no error")
            XCTAssertEqual(visibleNames(copy.target), [])
            let foreign = isSymbolic ? outside : failure?.affectedPaths.first?.appendingPathComponent("empty folder")
            XCTAssertNil(try quarantine(at: XCTUnwrap(foreign)))
        }
    }

    /// F5 without a clone must not change. Only `fcopyfile` touches its quarantine, and it keeps flags and the identifier.
    func testOrdinaryCopyKeepsItsStepsAndValues() async throws {
        for (choice, events) in [(nil, ["afterCopyData"]), (.keepBoth, ["afterCopyData"]),
                                 (.replace, ["afterCopyData", "stagingPrepared", "exchangePublished"])]
            as [(CopyConflictChoice?, [String])] {
            for kind in MarkedCopy.Kind.allCases {
                let copy = try MarkedCopy(in: base(), kind, choice), log = NameLog()
                copy.isOrdinary = true
                copy.fault = { event, _, _ in log.append(event) }
                let failure = await copy.run()
                XCTAssertNil(failure, failure?.localizedDescription ?? "")
                XCTAssertEqual(log.names, events, "\(kind)")
                XCTAssertEqual(copy.exclusiveRenames, 0)
                for item in try allItems(below: copy.destination) {
                    let source = copy.source.path + item.path.dropFirst(copy.destination.path.count)
                    let expected = try quarantine(at: URL(fileURLWithPath: source))
                    let value = try quarantine(at: item)
                    XCTAssertEqual(value.map(flagsAndIdentifier), expected.map(flagsAndIdentifier), item.path)
                    if expected != nil { XCTAssertNotEqual(value, expected, "fcopyfile no longer changes the value") }
                }
            }
        }
    }

    func testRunnerWithoutMarkingMustFail() async throws {
        let root = try base()
        let error = await failure {
            _ = try await PlainRunner().copyAsync([], to: root, quarantine: nil, expectedSourceIdentities: nil,
                                                  expectedTargetIdentity: try FileObjectIdentity.capture(at: root),
                                                  progress: { _ in }, resolveConflict: nil)
        }
        XCTAssertNotNil(error)
    }

    // MARK: FTP and SFTP

    func testDownloadIsMarkedBeforeItsFinalNameExists() async throws {
        for download in Download.allCases {
            for size in [0, 300_000] {
                let root = try base(), destination = root.appendingPathComponent("file"), payload = randomData(size), log = NameLog()
                var calls = FileQuarantine.Calls()
                let write = calls.write
                calls.write = { descriptor, value in
                    log.append(FileManager.default.fileExists(atPath: destination.path) ? "too late" : "hidden")
                    var info = stat()
                    XCTAssertEqual(fstat(descriptor, &info), 0)
                    XCTAssertEqual(Int(info.st_size), size, "\(download) was marked before its last byte")
                    return write(descriptor, value)
                }
                try await download.run(payload, to: destination,
                                       quarantine: .fixed(FileQuarantine(value: quarantineValue, calls: calls)))
                XCTAssertEqual(log.names, ["hidden"], "\(download)")
                XCTAssertEqual(try quarantine(at: destination), quarantineValue, "\(download)")
                XCTAssertEqual(try Data(contentsOf: destination), payload)
                XCTAssertEqual(try listedNames(in: root), ["file"])
            }
        }
    }

    func testDownloadStopsWithoutAQuarantine() async throws {
        func failing(_ write: @escaping @Sendable (Int32, Data) -> Int32) -> FileQuarantineSource {
            .fixed(FileQuarantine(value: quarantineValue, calls: .init(write: write)))
        }
        let sources: [(String, FileQuarantineSource)] = [
            ("source", FileQuarantineSource { throw POSIXError(.EIO) }), ("none", FileQuarantineSource { nil }),
            ("empty", .fixed(FileQuarantine(value: Data()))), ("write", failing { _, _ in EIO }), ("lost", failing { _, _ in 0 })
        ]
        for (name, source) in sources {
            for download in Download.allCases {
                let root = try base()
                let error = await failure {
                    try await download.run(Data("payload".utf8), to: root.appendingPathComponent("file"), quarantine: source)
                }
                XCTAssertTrue(error is FileQuarantineError, "\(download) \(name): \(String(describing: error))")
                XCTAssertEqual(try listedNames(in: root), [], "\(download) \(name)")
            }
            let panel = try PanelDownload(in: base(), source: source)
            let error = await failure { try await panel.run() }
            XCTAssertNotNil(error, name)
            XCTAssertEqual(try listedNames(in: panel.target), [], name)
        }
    }

    func testDownloadsOfReservedNamesAreRefusedBeforeAnyWrite() async throws {
        let source = FileQuarantineSource.fixed(FileQuarantine(
            value: quarantineValue, calls: .init(write: { _, _ in EIO }, storage: { _ in .attributeFiles })))
        for download in Download.allCases {
            let root = try base(), read = OnceFlag()
            let error = await failure {
                try await download.run(Data("payload".utf8), to: root.appendingPathComponent("._file"), quarantine: source) { _, _, _ in
                    _ = read.claim()
                }
            }
            XCTAssertEqual(error as? FileQuarantineError, .reservedName("._file"), "\(download)")
            XCTAssertEqual(try listedNames(in: root), [])
        }
        let panel = try PanelDownload(in: base(), source: source, extra: "._nested")
        let error = await failure { try await panel.run() }
        XCTAssertEqual(error as? FileQuarantineError, .reservedName("._nested"))
        XCTAssertEqual(panel.reads.names, [])
        XCTAssertEqual(try listedNames(in: panel.target), [])
    }

    func testPanelDownloadMarksFilesAndFoldersWithOneValue() async throws {
        for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
            try await verifyPanelDownload(in: try base(), choice)
        }
    }

    /// exFAT and FAT have no hard links, so a download is published as an exclusively created copy.
    func testExclusiveCopyIsMarkedBeforeItsFirstByteAndAfterTheLast() throws {
        for size in [0, 300_000] {
            let root = try base(), item = root.appendingPathComponent("source"), copy = root.appendingPathComponent("copy")
            try randomData(size).write(to: item)
            try setQuarantine(quarantineValue, at: item)
            let source = FileExchange.OpenFile(open(item.path, O_RDONLY)), folder = try FileExchange.Directory(root, expected: nil)
            let sizes = NameLog(), states = NameLog()
            var calls = FileQuarantine.Calls()
            let write = calls.write
            calls.write = { descriptor, value in
                var info = stat()
                sizes.append(fstat(descriptor, &info) == 0 ? "\(info.st_size)" : "unreadable")
                return write(descriptor, value)
            }
            let snapshot = try FileExchange.copyFile(
                source.descriptor, from: item, to: "copy", in: folder.descriptor, at: copy, requiresAttributes: false,
                quarantine: FileQuarantine(value: quarantineValue, calls: calls), step: .publish
            ) { event, _, _ in
                let value = try XCTUnwrap(quarantine(at: copy))
                XCTAssertEqual(flagsAndIdentifier(value), flagsAndIdentifier(quarantineValue), event)
                if event == "publishPlaced" { states.append(value == quarantineValue ? "exact" : "changed") }
            }
            XCTAssertEqual(sizes.names, ["0", "\(size)"])
            XCTAssertEqual(states.names, ["exact"])
            XCTAssertEqual(try quarantine(at: copy), quarantineValue)
            XCTAssertTrue(snapshot.matchesCurrent(at: copy))
            XCTAssertThrowsError(try FileExchange.copyFile(
                source.descriptor, from: item, to: "other", in: folder.descriptor, at: root.appendingPathComponent("other"),
                requiresAttributes: false, quarantine: FileQuarantine(value: quarantineValue, calls: .init(write: { _, _ in EIO })),
                step: .publish, fault: nil)) { XCTAssertTrue($0 is FileQuarantineError, "\($0)") }
            XCTAssertEqual(try listedNames(in: root), ["copy", "source"])
        }
    }

    // MARK: Fixtures

    private func base() throws -> URL {
        let base = fixtureParent.appendingPathComponent("RCQuarantine-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(base) }
        return base
    }

    private func fixture(_ name: String) throws -> URL {
        #if SWIFT_PACKAGE
        return try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil))
        #else
        return try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
        #endif
    }

    private func firstFile(in index: ArchiveIndex, folder: String = "", prefix: String = "") throws -> String? {
        let items = try index.items(in: folder)
        if let file = items.first(where: { $0.kind == .file }) { return prefix + file.name }
        for item in items where item.kind == .directory {
            if let path = try firstFile(in: index, folder: item.path, prefix: prefix + item.name + "/") { return path }
        }
        return nil
    }

    private func paths(in index: ArchiveIndex) throws -> [String] { try archivePaths(in: index) }

    private func select(_ paths: [String], from archive: URL, to destination: URL,
                        calls: FileQuarantine.Calls = FileQuarantine.Calls(),
                        observe: @escaping @Sendable () -> Void = {}) async throws {
        let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: paths, destination: destination)
        let operations = SafeFileOperations(history: OperationHistory(), copyFault: { _, _, _ in observe() },
                                            calls: FileOperationCalls(renameExclusively: { first, name, second, newName in
            defer { observe() }
            return FileOperationCalls().renameExclusively(first, name, second, newName)
        }, trash: { _ in throw POSIXError(.EPERM) }))
        try await plan.execute(using: operations, progress: { _ in observe() }, quarantineCalls: calls)
    }
}

/// Opt-in and local only, see `DiskImageTestCase`. exFAT and FAT keep attributes in "._name" files.
@MainActor
final class DiskImageQuarantineTests: DiskImageTestCase {
    private let fat = ["exfat", "fat32"]

    private func onVolume(_ name: String, _ body: (URL, URL) async throws -> Void) async throws {
        // Extraction needs 64 MiB of free space, so it has its own larger images.
        let mount = try mountPoint(name + "-large"), base = mount.appendingPathComponent("RCCopyFailure")
        try resetVolume(mount)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        try await body(try temporarySource(), base)
        try resetVolume(mount)
    }

    func testWholeExtractionOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            try await onVolume(volume) { source, base in
                let archive = try makeArchive(in: source, format: "tar")
                try setQuarantine(quarantineValue, at: archive)
                let published = PublishedItems()
                let service = SystemArchiveService(moveItem: { source, target in
                    try FileManager.default.moveItem(at: source, to: target)
                    published.record(try unmarkedItems(below: target), moving: target.lastPathComponent)
                })
                _ = try await service.extractArchive(archive, to: base)
                XCTAssertEqual(published.unmarked, [], "\(volume): published without quarantine")
                XCTAssertEqual(visibleNames(base), ["Test.app", "empty", "empty.txt", "implicit", "readonly.txt"], volume)
                XCTAssertEqual(try unmarkedItems(below: base, includingRoot: false), [], volume)
                XCTAssertNil(try quarantine(at: base), volume)
                XCTAssertEqual(stagingNames(base), [], volume)
            }
        }
    }

    /// Two moves are done and the third fails. The attribute files must return with their items.
    func testRollbackLeavesNothingOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            try await onVolume(volume) { source, base in
                let archive = try makeArchive(in: source, format: "tar"), count = MoveCounter()
                try setQuarantine(quarantineValue, at: archive)
                let service = SystemArchiveService(moveItem: { source, target in
                    if count.next() == 3 { throw POSIXError(.EIO) }
                    try FileManager.default.moveItem(at: source, to: target)
                })
                do {
                    _ = try await service.extractArchive(archive, to: base)
                    XCTFail("\(volume): extraction succeeded")
                } catch { XCTAssertEqual((error as? POSIXError)?.code, .EIO, "\(volume): \(error)") }
                XCTAssertEqual(try listedNames(in: base), [], volume)
            }
        }
    }

    func testReservedNamesAreRefusedOnExFATAndFAT() async throws {
        for volume in fat {
            for names in reservedNames {
                try await onVolume(volume) { source, base in
                    let archive = try makeHostileArchive(in: source, names: names)
                    try setQuarantine(quarantineValue, at: archive)
                    do {
                        _ = try await SystemArchiveService().extractArchive(archive, to: base)
                        XCTFail("\(volume) \(names): extraction succeeded")
                    } catch { assertReserved(error, names) }
                    XCTAssertEqual(try listedNames(in: base), [], "\(volume) \(names)")
                }
            }
        }
    }

    func testMacArchivesWithAttributesOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            for format in macFormats {
                try await onVolume(volume) { source, base in try await verifyMacArchive(format, from: source, in: base) }
            }
        }
    }

    func testAccentedNamesAreMarkedOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            try await onVolume(volume) { source, base in try await verifyAccentedNames(from: source, in: base) }
        }
    }

    /// If the volume keeps both folders, both must be marked. Otherwise they are one folder.
    func testBothUnicodeFormsOfAFolderAreMarkedOnExFATAndFAT() async throws {
        for volume in fat {
            try await onVolume(volume) { source, base in
                let archive = try makeUnicodeArchive(in: source)
                do {
                    _ = try await SystemArchiveService().extractArchive(archive, to: base)
                    XCTAssertEqual(try unmarkedItems(below: base, includingRoot: false), [], volume)
                } catch {
                    XCTAssertEqual(try listedNames(in: base), [], "\(volume): \(error)")
                }
                // The system may remove an item only by the form that created its name.
                for name in unicodeNames { _ = rename(base.path + "/" + name, base.path + "/removable-\(UUID())") }
            }
        }
    }

    func testMarkedCopyAndUndoOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            for kind in MarkedCopy.Kind.allCases {
                for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                    try await onVolume(volume) { _, base in try await verifyMarkedCopy(in: base, kind, choice) }
                }
            }
        }
    }

    func testSelectionAndPanelDownloadOnEveryVolume() async throws {
        for volume in ["apfs", "hfs"] + fat {
            try await onVolume(volume) { source, base in
                let archive = try makeArchive(in: source, format: "zip")
                try setQuarantine(quarantineValue, at: archive)
                let names = ["Test.app/Contents/MacOS/tool", "empty.txt", "implicit/deep/file", "readonly.txt"]
                let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: names, destination: base)
                let history = OperationHistory()
                try await plan.execute(using: withoutTrash(history), progress: { _ in })
                XCTAssertEqual(visibleNames(base), ["Test.app", "empty.txt", "implicit", "readonly.txt"], volume)
                XCTAssertEqual(try unmarkedItems(below: base, includingRoot: false), [], volume)
                try history.undo()
                XCTAssertEqual(visibleNames(base) + stagingNames(base), [], volume)
            }
            for choice in [nil, .keepBoth, .replace] as [CopyConflictChoice?] {
                try await onVolume(volume) { _, base in try await verifyPanelDownload(in: base, choice) }
            }
        }
    }

    func testDirectDownloadsAreMarkedOnExFATAndFAT() async throws {
        for volume in fat {
            for download in Download.allCases {
                for size in [0, 300_000] {
                    try await onVolume(volume) { _, base in
                        let destination = base.appendingPathComponent("file"), payload = randomData(size), looks = NameLog()
                        try await download.run(payload, to: destination, hook: { event, _, _ in
                            guard event != "publishStarting" else { return }
                            let value = try XCTUnwrap(quarantine(at: destination), event)
                            XCTAssertEqual(flagsAndIdentifier(value), flagsAndIdentifier(quarantineValue), event)
                            looks.append(event)
                        })
                        XCTAssertTrue(looks.names.contains("publishPlaced"), "\(volume) \(download)")
                        XCTAssertEqual(try quarantine(at: destination), quarantineValue, "\(volume) \(download) \(size)")
                        XCTAssertEqual(try Data(contentsOf: destination), payload)
                        XCTAssertEqual(visibleNames(base) + stagingNames(base), ["file"])
                    }
                }
            }
        }
    }

    func testForeignAttributeNameIsNeverReplacedOnExFATAndFAT() async throws {
        for volume in fat {
            try await onVolume(volume) { source, base in
                let archive = try makeArchive(in: source, format: "tar")
                try setQuarantine(quarantineValue, at: archive)
                let foreign = base.appendingPathComponent("._empty.txt")
                try Data("my notes".utf8).write(to: foreign)
                do {
                    _ = try await SystemArchiveService().extractArchive(archive, to: base)
                    XCTFail("\(volume): extraction succeeded")
                } catch {
                    guard case FileManagerError.destinationExists(let url) = error else {
                        XCTFail("\(volume): \(error)")
                        return
                    }
                    XCTAssertEqual(url.lastPathComponent, "._empty.txt", volume)
                }
                XCTAssertEqual(try Data(contentsOf: foreign), Data("my notes".utf8), volume)
                XCTAssertEqual(try listedNames(in: base), ["._empty.txt"], volume)
            }
        }
    }

    private func stagingNames(_ folder: URL) -> [String] {
        ((try? listedNames(in: folder)) ?? []).filter { $0.contains("range-commander") }
    }
}

// MARK: Helpers

/// Both orders, and another letter case, which is the same name on most volumes.
private let hostileOrders = [["._item", "item"], ["item", "._item"], ["._ITEM", "item"], ["item", "._ITEM"]]

/// Names that the system cannot mark on exFAT and FAT.
private let reservedNames = hostileOrders + [["._lone"], ["folder/._lone"], ["._folder/item"]]

/// One folder name in both Unicode forms.
private let unicodeNames = ["složka é".precomposedStringWithCanonicalMapping, "složka é".decomposedStringWithCanonicalMapping]

private final class MoveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

/// A ZIP, because the tests know that libarchive extracts its entries "._name" as files. How it
/// handles them in a TAR is not proven. They contain AppleDouble data with their own quarantine.
private func makeHostileArchive(in root: URL, names: [String]) throws -> URL {
    let sample = root.appendingPathComponent("sample"), packed = root.appendingPathComponent("packed")
    try Data().write(to: sample)
    try setQuarantine(Data("0000;1;Hostile;".utf8), at: sample)
    guard copyfile(sample.path, packed.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0 else {
        throw POSIXError(.EIO)
    }
    let appleDouble = try Data(contentsOf: packed)
    XCTAssertEqual(Array(appleDouble.prefix(4)), [0x00, 0x05, 0x16, 0x07])
    let url = root.appendingPathComponent("hostile.zip")
    let archive = try Archive(url: url, accessMode: .create)
    for name in names {
        let data = (name as NSString).lastPathComponent.hasPrefix("._") ? appleDouble : Data("contents".utf8)
        try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
            data.subdata(in: Int(position)..<Int(position) + size)
        }
    }
    return url
}

/// A quarantined ZIP with one file in each Unicode form of a folder that it does not list.
private func makeUnicodeArchive(in root: URL) throws -> URL {
    let url = root.appendingPathComponent("unicode.zip"), archive = try Archive(url: url, accessMode: .create)
    for (index, name) in unicodeNames.enumerated() {
        try archive.addEntry(with: "\(name)/\(index).txt", type: .file, uncompressedSize: Int64(1)) { _, _ in Data("x".utf8) }
    }
    try setQuarantine(quarantineValue, at: url)
    return url
}

/// A TAR whose extended headers set another quarantine.
private func makeAttributeArchive(in root: URL) throws -> URL {
    func entry(_ name: String, _ data: Data, type: String) -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) { header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8) }
        func octal(_ number: Int, _ digits: Int) -> String {
            let text = String(number, radix: 8)
            return String(repeating: "0", count: digits - text.count) + text
        }
        put(name, at: 0); put(octal(0o755, 7), at: 100); put(octal(0, 7), at: 108); put(octal(0, 7), at: 116)
        put(octal(data.count, 11), at: 124); put(octal(1_000_000_000, 11), at: 136); put("        ", at: 148)
        put(type, at: 156); put("ustar", at: 257); put("00", at: 263)
        put(octal(header.reduce(0) { $0 + Int($1) }, 6) + "\0 ", at: 148)
        return Data(header) + data + Data(count: (512 - data.count % 512) % 512)
    }
    func record(_ text: String) -> String {
        var length = text.utf8.count + 2
        while String(length).utf8.count + text.utf8.count + 2 != length { length = String(length).utf8.count + text.utf8.count + 2 }
        return "\(length) \(text)\n"
    }
    let records = record("SCHILY.xattr.com.apple.quarantine=0000;1;Hostile;")
        + record("LIBARCHIVE.xattr.com.apple.quarantine=" + Data("0000;1;Hostile;".utf8).base64EncodedString())
    let archive = entry("PaxHeaders/item", Data(records.utf8), type: "x") + entry("item", Data("contents".utf8), type: "0")
    let url = root.appendingPathComponent("attributes.tar")
    try (archive + Data(count: 1_024)).write(to: url)
    return url
}

/// An application with an executable, an empty folder, an empty file, a read-only file, and
/// folders that the archive does not list.
private func makeArchive(in root: URL, format: String) throws -> URL {
    let source = root.appendingPathComponent("source-\(format)")
    for folder in ["Test.app/Contents/MacOS", "empty", "implicit/deep"] {
        try FileManager.default.createDirectory(at: source.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    // Never executed.
    for (path, text, mode) in [("Test.app/Contents/MacOS/tool", "#!/bin/sh\nexit 1\n", 0o755), ("empty.txt", "", 0o644),
                               ("readonly.txt", "read only", 0o444), ("implicit/deep/file", "nested", 0o644)] {
        let file = source.appendingPathComponent(path)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }
    for item in try allItems(below: source).sorted(by: { $0.path.count > $1.path.count }) {
        var times = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
        guard utimes(item.path, &times) == 0 else { throw POSIXError(.EIO) }
    }
    let archive = root.appendingPathComponent("archive.\(format)")
    let options = ["zip": ["--format", "zip"], "tar": ["--format", "ustar"], "tar.gz": ["--format", "ustar", "-z"],
                   "tar.xz": ["--format", "ustar", "-J"], "7z": ["--format", "7zip", "--options", "7zip:compression=store"]]
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    process.environment = ["COPYFILE_DISABLE": "1"]
    process.arguments = ["-c", "--no-xattrs", "--no-mac-metadata"] + (options[format] ?? [])
        + ["-f", archive.path, "-C", source.path, "Test.app", "empty", "empty.txt", "implicit/deep/file", "readonly.txt"]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
    return archive
}

private final class PublishedItems: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: (names: Set<String>, unmarked: Set<String>) = ([], [])
    var names: [String] { lock.withLock { storage.names.sorted() } }
    var unmarked: [String] { lock.withLock { storage.unmarked.sorted() } }
    func record(_ items: [String], moving name: String) {
        lock.withLock {
            storage.names.insert(name)
            storage.unmarked.formUnion(items)
        }
    }
}

private func quarantine(at url: URL) throws -> Data? {
    var value = [UInt8](repeating: 0, count: 4_096)
    let count = getxattr(url.path, quarantineName, &value, value.count, 0, XATTR_NOFOLLOW)
    if count < 0 {
        guard errno == ENOATTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return nil
    }
    return Data(value.prefix(count))
}

private func setQuarantine(_ value: Data, at url: URL) throws {
    let result = value.withUnsafeBytes { setxattr(url.path, quarantineName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

@MainActor
private func failure(_ body: () async throws -> Void) async -> Error? {
    do { try await body(); return nil } catch { return error }
}

private func listedNames(in folder: URL) throws -> [String] { try listedNames(atPath: folder.path) }

/// The item itself and everything below it, without following links.
private func allItems(below root: URL) throws -> [URL] {
    var info = stat()
    guard lstat(root.path, &info) == 0 else { throw POSIXError(.ENOENT) }
    guard info.st_mode & S_IFMT == S_IFDIR else { return [root] }
    return try [root] + listedNames(in: root)
        .flatMap { try allItems(below: root.appendingPathComponent($0)) }
}

/// Items that do not have exactly the value of the archive. exFAT and FAT store the attributes of
/// "name" in "._name", so there it is not an item and the system refuses to read its attributes.
private func unmarkedItems(below root: URL, includingRoot: Bool = true) throws -> [String] {
    var volume = statfs()
    guard statfs(root.path, &volume) == 0 else { throw POSIXError(.EIO) }
    let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    let usesAttributeFiles = type == "exfat" || type == "msdos"
    return try allItems(below: root).dropFirst(includingRoot ? 0 : 1).compactMap { item in
        let name = item.lastPathComponent
        var info = stat()
        if usesAttributeFiles, name.hasPrefix("._"),
           lstat(item.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst(2))).path, &info) == 0 {
            return nil
        }
        let value = try quarantine(at: item)
        guard value != quarantineValue else { return nil }
        return item.lastPathComponent + ": " + (value.map { String(decoding: $0, as: UTF8.self) } ?? "none")
    }
}

/// What `fcopyfile` keeps. It changes the time and the agent.
private func flagsAndIdentifier(_ value: Data) -> [Substring] {
    let fields = String(decoding: value, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
    return [fields.first ?? "", fields.last ?? ""]
}

private func path(of descriptor: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    return fcntl(descriptor, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : ""
}

/// Every entry below a folder of the archive. `item.path` is only an identifier in the index.
private func archivePaths(in index: ArchiveIndex, folder: String = "", prefix: String = "") throws -> [String] {
    try index.items(in: folder).flatMap { item in
        [prefix + item.name] + (item.kind == .directory
            ? try archivePaths(in: index, folder: item.path, prefix: prefix + item.name + "/") : [])
    }
}

private func assertReserved(_ error: Error?, _ names: [String], file: StaticString = #filePath, line: UInt = #line) {
    guard case .reservedName(let name) = error as? FileQuarantineError else {
        return XCTFail("\(names): \(String(describing: error))", file: file, line: line)
    }
    XCTAssertTrue(names.contains { $0.contains(name) } && name.hasPrefix("._"), "\(names): \(name)", file: file, line: line)
    XCTAssertTrue(error?.localizedDescription.contains(name) == true, file: file, line: line)
}

private final class NameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var names: [String] { lock.withLock { storage } }
    func append(_ name: String) { add([name]) }
    func add(_ names: [String]) { lock.withLock { storage += names } }
}

/// Nothing here replaces an item. If it did, it would fail instead of using the real Trash.
@MainActor
private func withoutTrash(_ history: OperationHistory) -> SafeFileOperations {
    SafeFileOperations(history: history, calls: FileOperationCalls(trash: { _ in throw POSIXError(.EPERM) }))
}

private func visibleNames(_ folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
}

// MARK: - Scenarios shared by APFS and the disk images

private let macFormats = ["zip", "tar", "tar.gz"]

@MainActor
private func verifyMacArchive(_ format: String, from root: URL, in base: URL,
                              calls: FileQuarantine.Calls = FileQuarantine.Calls()) async throws {
    let source = root.appendingPathComponent("source/Folder"), archive = root.appendingPathComponent("mac.\(format)")
    try FileManager.default.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
    for name in ["note.txt", "sub/plain.txt"] {
        let file = source.appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        guard setxattr(file.path, "com.example.range-commander", "own", 3, 0, 0) == 0 else { throw POSIXError(.EIO) }
    }
    let process = Process()
    if format == "zip" {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, archive.path]
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = [format == "tar" ? "-cf" : "-czf", archive.path, "-C", source.deletingLastPathComponent().path, "Folder"]
    }
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
    if format != "tar.gz" {
        let name = (format == "zip" ? "__MACOSX/" : "") + "Folder/._note.txt"
        XCTAssertNotNil(try Data(contentsOf: archive).range(of: Data(name.utf8)), "\(format): another kind of archive")
    }
    try setQuarantine(quarantineValue, at: archive)
    let paths = try archivePaths(in: ArchiveIndex.open(archive))
    for whole in [true, false] {
        let out = base.appendingPathComponent(whole ? "all" : "selected")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        do {
            if whole {
                _ = try await SystemArchiveService(quarantineCalls: calls).extractArchive(archive, to: out)
            } else {
                let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: paths, destination: out)
                try await plan.execute(using: withoutTrash(OperationHistory()), progress: { _ in }, quarantineCalls: calls)
            }
        } catch {
            XCTFail("\(format) whole: \(whole), listed \(paths): \(error)")
            continue
        }
        for name in ["note.txt", "sub/plain.txt"] {
            XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("Folder/" + name), encoding: .utf8), name)
        }
        XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [], "\(format) whole: \(whole)")
        // On exFAT and FAT, "._name" next to "name" belongs to the system.
        let all = Set(try allItems(below: out).map(\.path))
        let lone = all.filter { path in
            let item = URL(fileURLWithPath: path), name = item.lastPathComponent
            return name.hasPrefix("._")
                && !all.contains(item.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst(2))).path)
        }
        XCTAssertEqual(lone, [], "\(format) whole: \(whole), listed \(paths)")
    }
}

/// Names in both Unicode forms must be marked wherever the same archive without quarantine can be extracted.
@MainActor
private func verifyAccentedNames(from root: URL, in base: URL) async throws {
    for (index, form) in [\String.precomposedStringWithCanonicalMapping, \.decomposedStringWithCanonicalMapping].enumerated() {
        let archive = root.appendingPathComponent("accents-\(index).zip"), writer = try Archive(url: archive, accessMode: .create)
        for name in ["žluťoučký.txt", "složka/kůň.txt"] {
            try writer.addEntry(with: name[keyPath: form], type: .file, uncompressedSize: Int64(1)) { _, _ in Data("x".utf8) }
        }
        var errors: [String?] = []
        for isMarked in [false, true] {
            if isMarked { try setQuarantine(quarantineValue, at: archive) }
            let out = base.appendingPathComponent("accents-\(index)-\(isMarked)")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
            let error = await failure { _ = try await SystemArchiveService().extractArchive(archive, to: out) }
            errors.append(error?.localizedDescription)
            if error == nil {
                XCTAssertEqual(visibleNames(out).count, 2, "form \(index) \(isMarked)")
                if isMarked { XCTAssertEqual(try unmarkedItems(below: out, includingRoot: false), [], "form \(index)") }
            } else {
                XCTAssertEqual(try listedNames(in: out), [], "form \(index) \(isMarked)")
            }
        }
        XCTAssertEqual(errors[0] == nil, errors[1] == nil, "form \(index): \(errors)")
    }
}

@MainActor
private func verifyMarkedCopy(in base: URL, _ kind: MarkedCopy.Kind, _ choice: CopyConflictChoice?,
                              unsupported: Bool = false) async throws {
    let copy = try MarkedCopy(in: base, kind, choice, unsupported: unsupported)
    let description = "\(base.deletingLastPathComponent().lastPathComponent) \(kind) \(String(describing: choice)) \(unsupported)"
    let expected = try itemSummary(copy.source), failure = await copy.run()
    XCTAssertNil(failure, "\(description): \(failure?.localizedDescription ?? "")")
    guard failure == nil else { return }
    XCTAssertEqual(copy.outcomes, [choice == .replace ? .replaced : (choice == .keepBoth ? .keptBoth : .copied)], description)
    XCTAssertNotEqual(copy.watch.seen, [], "\(description): nothing was watched")
    XCTAssertEqual(copy.watch.problems, [], description)
    XCTAssertEqual(try unmarkedItems(below: copy.destination), [], description)
    XCTAssertEqual(try itemSummary(copy.destination), expected, description)
    XCTAssertEqual(copy.hidden, [], description)
    if choice != nil { copy.assertOriginal(at: choice == .replace ? copy.trash.appendingPathComponent("item") : copy.item, description) }
    XCTAssertNoThrow(try copy.history.undo(), description)
    copy.assertUnchanged(nil, description)
}

/// Permissions and contents of an item and everything below it.
private func itemSummary(_ root: URL) throws -> [String: String] {
    try Dictionary(uniqueKeysWithValues: allItems(below: root).filter { !$0.lastPathComponent.hasPrefix("._") }.map { item in
        var info = stat()
        guard lstat(item.path, &info) == 0 else { throw POSIXError(.EIO) }
        let data = info.st_mode & S_IFMT == S_IFREG ? try Data(contentsOf: item) : Data()
        return (String(item.path.dropFirst(root.path.count)), "\(info.st_mode) \(data.hashValue) \(data.count)")
    })
}

/// One copy of an extracted or downloaded item. Its Trash is always a folder of the test. Without
/// `unsupported` calls APFS and HFS+ rename items, and with them APFS does the same as exFAT and FAT.
@MainActor
private final class MarkedCopy {
    enum Kind: CaseIterable { case file, emptyFile, folder }

    let root: URL, target: URL, trash: URL, source: URL, item: URL, destination: URL
    let history = OperationHistory()
    let watch: PublicationWatch
    var fault: FileOperationFault = { _, _, _ in }
    var beforePublication: @Sendable () -> Void = {}
    var onPublished: @Sendable () -> Void = {}
    var isOrdinary = false
    private(set) var outcomes: [CopyItemResult.Outcome] = []
    private let choice: CopyConflictChoice?, kind: Kind, calls: FileQuarantine.Calls, unsupported: Bool
    private let renames = NameLog()

    var exclusiveRenames: Int { renames.names.count }
    var hidden: [String] { ((try? listedNames(in: target)) ?? []).filter { $0.contains("range-commander") } }
    /// The item that is marked last.
    var lastItem: URL { kind == .folder ? destination.appendingPathComponent("empty folder") : destination }

    init(in base: URL, _ kind: Kind, _ choice: CopyConflictChoice?, calls: FileQuarantine.Calls = FileQuarantine.Calls(),
         unsupported: Bool = false) throws {
        (self.kind, self.choice, self.calls, self.unsupported) = (kind, choice, calls, unsupported)
        root = FileDropPlanner.physicalSystemAliasURL(base)
        (target, trash) = (root.appendingPathComponent("target"), root.appendingPathComponent("test-trash"))
        source = root.appendingPathComponent("source/item")
        item = target.appendingPathComponent("item")
        destination = target.appendingPathComponent(choice == .keepBoth ? "item (2)" : "item")
        for folder in [target, trash, source.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func file(_ url: URL, _ text: String, mode: Int = 0o644) throws {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            // A downloaded file already has this value and a downloaded folder has none.
            try setQuarantine(quarantineValue, at: url)
        }
        switch kind {
        case .file: try file(source, "#!/bin/sh\nexit 1\n", mode: 0o755) // never executed
        case .emptyFile: try file(source, "")
        case .folder:
            for folder in ["sub", "empty folder"] {
                try FileManager.default.createDirectory(at: source.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            try file(source.appendingPathComponent("sub/tool"), "#!/bin/sh\nexit 1\n", mode: 0o755)
            try file(source.appendingPathComponent("empty.txt"), "")
        }
        if choice != nil { try Data("original".utf8).write(to: item) }
        watch = PublicationWatch(destination, original: choice == .replace ? try FileObjectIdentity.capture(at: item) : nil)
    }

    /// Returns the failure, or nil if the item was copied.
    func run() async -> LocalCopyExecutionFailure? {
        let (fault, before, published) = (fault, beforePublication, onPublished)
        let (watch, renames, trash, choice, unsupported) = (watch, renames, trash, choice, unsupported)
        let operations = SafeFileOperations(history: history, copyFault: { event, first, second in
            if event == "publishStarting" { before() }
            watch.look(event)
            if event == "publishPlaced" { published() }
            try fault(event, first, second)
        }, calls: FileOperationCalls(swap: { first, second in
            guard !unsupported else { return ENOTSUP }
            let code = FileOperationEngine.swap(first, second)
            if watch.look("swap") { published() }
            return code
        }, renameExclusively: { folder, name, newFolder, newName in
            renames.append(newName)
            guard !unsupported else { return ENOTSUP }
            before()
            let code = FileOperationCalls().renameExclusively(folder, name, newFolder, newName)
            // Where the real call is not supported, the events above follow.
            if watch.look("rename") { published() }
            return code
        }, clone: isOrdinary ? withoutClones.clone : FileOperationCalls().clone, trash: { original in
            let trashed = trash.appendingPathComponent(original.lastPathComponent)
            try FileManager.default.moveItem(at: original, to: trashed)
            return trashed
        }))
        do {
            let conflict: CopyConflictResolver = { _, _ in .init(choice: choice ?? .cancel) }
            let sources = [try FileObjectIdentity.capture(at: source)], folder = try FileObjectIdentity.capture(at: target)
            let results = isOrdinary
                ? try await operations.copyAsync([source], to: target, expectedSourceIdentities: sources,
                                                 expectedTargetIdentity: folder, progress: { _ in }, resolveConflict: conflict)
                : try await operations.copyAsync([source], to: target, quarantine: FileQuarantine(value: quarantineValue, calls: calls),
                                                 expectedSourceIdentities: sources, expectedTargetIdentity: folder,
                                                 progress: { _ in }, resolveConflict: conflict)
            outcomes = results.map(\.outcome)
            return nil
        } catch {
            return error as? LocalCopyExecutionFailure ?? LocalCopyExecutionFailure(error, disposition: .partialUncertain)
        }
    }

    func assertOriginal(at url: URL, _ description: String) {
        XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "original", description)
        XCTAssertNil(try? quarantine(at: url), "\(description): the original was marked")
    }

    /// The target is as it was. A failure must say that it is.
    func assertUnchanged(_ failure: LocalCopyExecutionFailure?, _ description: String) {
        if let failure {
            XCTAssertEqual(failure.disposition, .clean, "\(description): \(failure.localizedDescription)")
            XCTAssertFalse(history.canUndo, description)
        }
        XCTAssertEqual(visibleNames(target), choice == nil ? [] : ["item"], description)
        if choice != nil { assertOriginal(at: item, description) }
        XCTAssertEqual(hidden, [], description)
        XCTAssertEqual(visibleNames(trash), [], description)
    }

    func assertForeign(at url: URL, _ description: String) {
        XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "foreign", description)
        XCTAssertNil(try? quarantine(at: url), "\(description): a foreign item was marked")
    }
}

/// Looks at the final name whenever it can change. Anything new there must already be marked.
private final class PublicationWatch: @unchecked Sendable {
    private let destination: URL, original: FileObjectIdentity?
    private let events = NameLog(), failures = NameLog()
    var seen: [String] { events.names }
    var problems: [String] { failures.names }

    init(_ destination: URL, original: FileObjectIdentity?) { (self.destination, self.original) = (destination, original) }

    /// Returns true if something new has the final name.
    @discardableResult
    func look(_ event: String) -> Bool {
        guard let current = try? FileObjectIdentity.capture(at: destination), current != original else { return false }
        let isCopying = event == "publishCopying"
        // Our empty folder has the name for a moment before the marked one is renamed over it.
        if isCopying, current.kind == mode_t(S_IFDIR), (try? listedNames(in: destination)) == [] { return false }
        events.append(event)
        do {
            let problems = try isCopying
                ? (quarantine(at: destination).map(flagsAndIdentifier) == flagsAndIdentifier(quarantineValue) ? [] : ["not marked"])
                : unmarkedItems(below: destination)
            failures.add(problems.map { "\(event): \($0)" })
        } catch { failures.append("\(event): \(error)") }
        return true
    }
}

@MainActor
private func verifyPanelDownload(in base: URL, _ choice: CopyConflictChoice?) async throws {
    let makes = NameLog()
    let panel = try PanelDownload(in: base, source: FileQuarantineSource {
        makes.append("made")
        return FileQuarantine(value: quarantineValue)
    }, choice: choice)
    let description = "\(base.deletingLastPathComponent().lastPathComponent) \(String(describing: choice))"
    try await panel.run()
    let folder = panel.target.appendingPathComponent(choice == .keepBoth ? "folder (2)" : "folder")
    XCTAssertEqual(makes.names, ["made"], "\(description): one value for the whole download")
    XCTAssertEqual(panel.reads.names.sorted(), ["/folder/empty.txt", "/folder/sub/tool"], description)
    XCTAssertEqual(try unmarkedItems(below: folder), [], description)
    XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("sub/tool"), encoding: .utf8), "/folder/sub/tool")
    XCTAssertEqual(try listedNames(in: panel.target).filter { $0.lowercased().contains("range") }, [], description)
    if choice == .keepBoth {
        XCTAssertNil(try quarantine(at: panel.target.appendingPathComponent("folder")), "\(description): the original was marked")
    }
    XCTAssertNoThrow(try panel.history.undo(), description)
    XCTAssertEqual(visibleNames(panel.target), choice == nil ? [] : ["folder"], description)
    if choice != nil { XCTAssertNil(try quarantine(at: panel.target.appendingPathComponent("folder")), description) }
}

/// A panel download from a server in memory. Its Trash is a folder of the test.
@MainActor
private final class PanelDownload {
    let target: URL, reads = NameLog(), history = OperationHistory()
    private let service: TreeService, operations: SafeFileOperations, choice: CopyConflictChoice?

    init(in base: URL, source: FileQuarantineSource, extra: String? = nil, choice: CopyConflictChoice? = nil) throws {
        let root = FileDropPlanner.physicalSystemAliasURL(base), trash = root.appendingPathComponent("test-trash")
        target = root.appendingPathComponent("target")
        self.choice = choice
        for folder in [target, trash] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        if choice != nil {
            try FileManager.default.createDirectory(at: target.appendingPathComponent("folder"), withIntermediateDirectories: false)
        }
        service = TreeService(quarantine: source, reads: reads, folders: [
            "/folder": ["sub", "empty.txt"] + (extra.map { [$0] } ?? []), "/folder/sub": ["tool"]])
        operations = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { item in
            let trashed = trash.appendingPathComponent(item.lastPathComponent)
            try FileManager.default.moveItem(at: item, to: trashed)
            return trashed
        }))
    }

    func run() async throws {
        let choice = choice
        let request = RemoteCopyRequest(
            service: service, uploading: false, paths: [URL(fileURLWithPath: "/folder")], target: target,
            location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: 22),
            localIdentities: [try FileObjectIdentity.capture(at: target)], sourceTabID: UUID(), destinationTabID: UUID())
        _ = try await RemoteTransferEngine(service: service).copy(request, runner: operations, progress: { _ in },
                                                                  conflict: { _ in .init(choice: choice ?? .cancel) })
    }
}

private struct TreeService: RemoteTransferService {
    let quarantine: FileQuarantineSource
    let reads: NameLog
    let folders: [String: [String]]

    private func entry(_ path: String) -> RemoteEntry {
        let isFolder = folders[path] != nil
        return RemoteEntry(name: RemotePath.name(path), isDirectory: isFolder, size: isFolder ? nil : Int64(contents(path).count),
                           modified: nil, isRegularFile: !isFolder)
    }
    private func contents(_ path: String) -> Data { path.hasSuffix("empty.txt") ? Data() : Data(path.utf8) }
    func list(_ path: String) async throws -> [RemoteEntry] { (folders[path] ?? []).map { entry(path + "/" + $0) } }
    func stat(_ path: String) async throws -> RemoteEntry? { entry(path) }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        reads.append(path)
        try await Download.sftp.run(contents(path), to: local, quarantine: quarantine)
    }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { throw POSIXError(.ENOTSUP) }
    func mkdir(_ path: String) async throws { throw POSIXError(.ENOTSUP) }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { throw POSIXError(.ENOTSUP) }
    func remove(_ path: String, directory: Bool) async throws { throw POSIXError(.ENOTSUP) }
}

/// A runner that does not know the call with a quarantine.
@MainActor
private struct PlainRunner: FileOperationRunning {
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] { [] }
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {}
}
