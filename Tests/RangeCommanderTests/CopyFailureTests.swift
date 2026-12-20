import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Copy failures caused by real system calls, not by an injected error.
@MainActor
final class CopyFailureTests: XCTestCase {
    // MARK: Files that cannot be copied

    func testUnreadableFileStopsFolderCopyWhereverItIs() async throws {
        try skipIfRoot()
        let names = ["a.txt", "b.txt", "c.txt"]
        // Directory order is not alphabetical, so each file in turn is also the first one.
        // A folder that contains only empty files has no data progress at all.
        for contents in ["contents", ""] {
            for unreadable in names {
                let f = try fixture()
                let folder = f.source.appendingPathComponent("folder")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                for name in names { try Data(contents.utf8).write(to: folder.appendingPathComponent(name)) }
                let before = try treeDescription(f.source)
                XCTAssertEqual(chmod(folder.appendingPathComponent(unreadable).path, 0), 0)

                let history = OperationHistory()
                let failure = try await copyFailure([folder], to: f.target, history: history)
                assertClean(failure, naming: unreadable, reason: EACCES, target: f.target, history: history)

                XCTAssertEqual(chmod(folder.appendingPathComponent(unreadable).path, 0o644), 0)
                XCTAssertEqual(try treeDescription(f.source), before)
            }
        }
    }

    func testUnreadableOnlyFileAndSingleFileAreNamed() async throws {
        try skipIfRoot()
        for inFolder in [true, false] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let secret = folder.appendingPathComponent("secret.txt")
            try Data("secret".utf8).write(to: secret)
            XCTAssertEqual(chmod(secret.path, 0), 0)

            let history = OperationHistory()
            let failure = try await copyFailure([inFolder ? folder : secret], to: f.target, history: history)
            assertClean(failure, naming: "secret.txt", reason: EACCES, target: f.target, history: history)
        }
    }

    func testUnreadableSubfolderStopsFolderCopy() async throws {
        try skipIfRoot()
        for mode in [mode_t(0), mode_t(0o444)] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            let locked = folder.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try Data("visible".utf8).write(to: folder.appendingPathComponent("visible.txt"))
            try Data("hidden".utf8).write(to: locked.appendingPathComponent("locked-child.txt"))
            XCTAssertEqual(chmod(locked.path, mode), 0)

            let history = OperationHistory()
            let failure = try await copyFailure([folder], to: f.target, history: history)
            XCTAssertEqual(failure?.disposition, .clean)
            XCTAssertTrue(failure?.localizedDescription.contains("locked") == true, failure?.localizedDescription ?? "")
            XCTAssertEqual(try treeDescription(f.target), [:])
            XCTAssertFalse(history.canUndo)
        }
    }

    func testSpecialFileStopsFolderCopyWithoutHanging() async throws {
        for contents in ["contents", ""] {
            try await inKillableProcess(contents) {
                let f = try fixture()
                let folder = f.source.appendingPathComponent("folder")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                for name in ["a.txt", "z.txt"] { try Data(contents.utf8).write(to: folder.appendingPathComponent(name)) }
                XCTAssertEqual(mkfifo(folder.appendingPathComponent("pipe").path, 0o600), 0)

                let history = OperationHistory()
                let failure = try await copyFailure([folder], to: f.target, history: history)
                assertClean(failure, naming: "pipe", reason: ENOTSUP, target: f.target, history: history)
            }
        }
    }

    /// `copyfile` creates links last, when the copied folder may already be read-only or locked.
    func testLinksInReadOnlyAndLockedFoldersAreCopied() async throws {
        try skipIfRoot()
        for contents in ["", "contents"] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            let readOnly = folder.appendingPathComponent("read-only"), locked = folder.appendingPathComponent("locked")
            for directory in [readOnly, locked] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: directory.appendingPathComponent("child.txt"))
                try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path,
                                                           withDestinationPath: "child.txt")
            }
            XCTAssertEqual(chmod(readOnly.path, 0o555), 0)
            XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)

            let history = OperationHistory()
            let results = try await SafeFileOperations(history: history).copyAsync(
                [folder], to: f.target, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTAssertEqual(results.map(\.outcome), [.copied])
            XCTAssertEqual(try treeDescription(f.target), try treeDescription(f.source), "contents: \(contents)")
            for name in ["read-only", "locked"] {
                let link = f.target.appendingPathComponent("folder/\(name)/link").path
                XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: link), "child.txt", contents)
            }
        }
    }

    /// Foundation may change the Unicode form of a name. Inside a copied folder every name must
    /// keep its exact bytes, or other systems and tools see a renamed item.
    func testNamesInsideACopiedFolderKeepTheirExactBytes() async throws {
        for contents in ["contents", ""] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            let composed = folder.path + "/" + "příliš".precomposedStringWithCanonicalMapping
            let decomposed = composed + "/" + "úpěl".decomposedStringWithCanonicalMapping
            for directory in [folder.path, composed, decomposed] {
                XCTAssertEqual(mkdir(directory, 0o755), 0)
                for name in ["žluťoučký.txt".precomposedStringWithCanonicalMapping,
                             "ďábelské.txt".decomposedStringWithCanonicalMapping] {
                    let descriptor = open(directory + "/" + name, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                    XCTAssertEqual(write(descriptor, contents, contents.utf8.count), contents.utf8.count)
                    close(descriptor)
                }
                XCTAssertEqual(symlink("kůň", directory + "/" + "odkaz-ě".precomposedStringWithCanonicalMapping), 0)
            }

            let results = try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [folder], to: f.target, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTAssertEqual(results.map(\.outcome), [.copied])
            let expected = exactNames(in: folder.path)
            XCTAssertEqual(expected.count, 11)
            XCTAssertEqual(exactNames(in: f.target.appendingPathComponent("folder").path), expected, "contents: \(contents)")
        }
    }

    /// `copyfile` also returns success when it cannot read the rest of a folder.
    func testItemMissingFromAFinishedFolderCopyIsAnError() async throws {
        let f = try fixture()
        let folder = f.source.appendingPathComponent("folder"), output = f.target.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let names = ["a.txt", "b.txt", "c.txt"]
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let before = try treeDescription(f.source)
        let missing = MissingItem(output)
        let history = OperationHistory()
        let failure = try await copyFailure([folder], to: f.target, history: history, progress: { value in
            if value.completed == 0, (value.completedBytes ?? 0) > 0 { missing.removeFirstItemDuringLastFile() }
        })
        let name = try XCTUnwrap(missing.name)
        XCTAssertTrue(failure?.localizedDescription.contains("folder/\(name)") == true, failure?.localizedDescription ?? "")
        XCTAssertEqual(failure?.wasCancellation, false)
        // The copy cannot know whether the missing item was deleted or moved elsewhere.
        XCTAssertEqual(failure?.disposition, .partialUncertain)
        XCTAssertEqual(try treeDescription(f.target), [:])
        XCTAssertEqual(try treeDescription(f.source), before)
        XCTAssertFalse(history.canUndo)
    }

    func testLaterFailureRollsBackEarlierItems() async throws {
        try skipIfRoot()
        let f = try fixture()
        let first = f.source.appendingPathComponent("first.txt")
        let earlier = f.source.appendingPathComponent("earlier")
        let folder = f.source.appendingPathComponent("folder")
        for directory in [earlier, folder] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data("readable".utf8).write(to: directory.appendingPathComponent("readable.txt"))
        }
        try Data("first".utf8).write(to: first)
        let secret = folder.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        XCTAssertEqual(chmod(secret.path, 0), 0)

        let history = OperationHistory()
        let failure = try await copyFailure([first, earlier, folder], to: f.target, history: history)
        assertClean(failure, naming: "secret.txt", reason: EACCES, target: f.target, history: history)
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
    }

    func testFailedReplacementKeepsTheExistingFolder() async throws {
        try skipIfRoot()
        for contents in ["contents", ""] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            let existing = f.target.appendingPathComponent("folder")
            for directory in [folder, existing] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            for name in ["a.txt", "b.txt", "secret.txt"] {
                try Data(contents.utf8).write(to: folder.appendingPathComponent(name))
            }
            try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
            let before = try treeDescription(f.target)
            XCTAssertEqual(chmod(folder.appendingPathComponent("secret.txt").path, 0), 0)

            let history = OperationHistory()
            let failure = try await copyFailure([folder], to: f.target, history: history,
                                                fault: neverCommitReplacement, choice: .replace)
            assertClean(failure, naming: "secret.txt", reason: EACCES, target: f.target, expected: before, history: history)
        }
    }

    // MARK: Cleanup removes only what the copy created

    func testFailedFolderCopyPreservesItemsItDidNotCreate() async throws {
        try skipIfRoot()
        for replace in [false, true] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let names = (0..<6).map { "file-\($0).txt" }
            for name in names { try writeOld("original", to: folder.appendingPathComponent(name)) }
            let existing = f.target.appendingPathComponent("folder")
            if replace {
                try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
                try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
            }
            let interference = Interference(root: f.root, source: folder, target: f.target, names: names)
            let history = OperationHistory()
            let failure = try await copyFailure([folder], to: f.target, history: history,
                                                fault: neverCommitReplacement, choice: .replace, calls: withoutClones,
                                                progress: { interference.handle($0) })
            XCTAssertNil(interference.error)
            let output = try XCTUnwrap(interference.output)
            let expected = interference.expected

            XCTAssertEqual(expected.count, 3)
            XCTAssertEqual(try textFiles(in: output), expected, "replace: \(replace)")
            if replace {
                XCTAssertEqual(try textFiles(in: existing), ["keep.txt": "keep"])
            }
            XCTAssertEqual(failure?.disposition, .partialUncertain)
            XCTAssertEqual(failure?.wasCancellation, false)
            XCTAssertEqual(failure?.affectedPaths.map(physicalPath), [physicalPath(output)])
            XCTAssertTrue(failure?.localizedDescription.contains(String(cString: strerror(EACCES))) == true,
                          failure?.localizedDescription ?? "")
            XCTAssertFalse(history.canUndo)
            for name in names { XCTAssertEqual(chmod(folder.appendingPathComponent(name).path, 0o644), 0) }
            XCTAssertEqual(try textFiles(in: folder), Dictionary(uniqueKeysWithValues: names.map { ($0, "original") }))
        }
    }

    func testCancelledCopyPreservesAFileThatReplacedItsOutput() async throws {
        for inFolder in [true, false] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let large = folder.appendingPathComponent("large.bin")
            try randomData(8 * 1_024 * 1_024).write(to: large)
            let output = f.target.appendingPathComponent(inFolder ? "folder/large.bin" : "large.bin")
            let once = OnceFlag()
            let history = OperationHistory()
            let failure = try await copyFailure([inFolder ? folder : large], to: f.target, history: history,
                                                calls: withoutClones, progress: { value in
                guard (value.completedBytes ?? 0) > 0, once.claim() else { return }
                replaceFile(at: output, with: "foreign", temporary: f.root)
                withUnsafeCurrentTask { $0?.cancel() }
            })
            XCTAssertEqual(try? String(contentsOf: output, encoding: .utf8), "foreign",
                           "The copy deleted a file it did not create (in folder: \(inFolder))")
            XCTAssertEqual(failure?.wasCancellation, true)
            XCTAssertEqual(failure?.disposition, .partialUncertain)
            XCTAssertFalse(history.canUndo)
        }
    }

    func testFailedFolderCopyRemovesItsReadOnlyAndLockedItems() async throws {
        let f = try fixture()
        let folder = f.source.appendingPathComponent("folder")
        for name in ["read-only", "locked", "protected"] {
            let directory = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: directory.appendingPathComponent("child.txt"))
        }
        let files = ["locked.txt", "protected.txt"]
        for name in files { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path,
                                                   withDestinationPath: "/nonexistent")
        for name in ["protected", "protected.txt"] {
            // macOS puts the same entry on Desktop, Documents and other home folders.
            try run("/bin/chmod", ["+a", "group:everyone deny delete", folder.appendingPathComponent(name).path])
        }
        XCTAssertEqual(chmod(folder.appendingPathComponent("read-only").path, 0o555), 0)
        for name in ["locked", "locked.txt"] {
            XCTAssertEqual(chflags(folder.appendingPathComponent(name).path, UInt32(UF_IMMUTABLE)), 0)
        }

        let history = OperationHistory()
        let failure = try await copyFailure([folder], to: f.target, history: history, fault: neverCommitReplacement)
        XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "")
        XCTAssertEqual(try treeDescription(f.target), [:])
        XCTAssertFalse(history.canUndo)
    }

    // MARK: Cancellation and the app state

    func testCancellingThePauseControlIsACancellationNotAnError() async throws {
        for inFolder in [true, false] {
            let f = try fixture()
            let folder = f.source.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let large = folder.appendingPathComponent("large.bin")
            try randomData(8 * 1_024 * 1_024).write(to: large)
            let box = ControlBox()
            // Cancels only the pause control, exactly while the copy waits inside copyfile.
            let control = LocalTransferControl { box.control?.cancel() }
            box.control = control
            let once = OnceFlag()
            let history = OperationHistory()
            let failure = try await LocalTransferControl.$current.withValue(control) {
                try await copyFailure([inFolder ? folder : large], to: f.target, history: history,
                                      calls: withoutClones, progress: { value in
                    if (value.completedBytes ?? 0) > 0, once.claim() { control.pause() }
                })
            }
            XCTAssertEqual(failure?.wasCancellation, true, failure?.localizedDescription ?? "")
            XCTAssertEqual(failure?.disposition, .clean)
            XCTAssertEqual(try treeDescription(f.target), [:])
            XCTAssertFalse(history.canUndo)
        }
    }

    func testAppCanQuitAfterACopyErrorAndOffersNoUndo() async throws {
        try skipIfRoot()
        let f = try fixture()
        let folder = f.source.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["a.txt", "secret.txt"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        XCTAssertEqual(chmod(folder.appendingPathComponent("secret.txt").path, 0), 0)
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(false, forKey: "confirmCopyAndMove")
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: f.source)
        model.rightPanel.navigate(to: f.target)
        for _ in 0..<500 where model.leftPanel.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))
        model.copySelection()
        XCTAssertTrue(model.hasRunningFileChange)
        for _ in 0..<500 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNil(model.mutationState)
        XCTAssertFalse(model.hasRunningFileChange, "Quit would wait for a transfer that already failed")
        XCTAssertEqual(model.completedTransfers.first?.outcome, .failed)
        XCTAssertTrue(model.errorMessage?.contains("secret.txt") == true, model.errorMessage ?? "no error")
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(try treeDescription(f.target), [:])
        model.cancelFileChangesForQuit()
        await model.waitForFileChanges()
    }

    // MARK: Writes that fail (RLIMIT_FSIZE returns EFBIG, like the 4 GB limit on FAT32)

    func testWriteErrorEndsEveryKindOfCopy() async throws {
        for operation in CopyScenario.allCases where operation != .emptyFolder {
            try await inKillableProcess(operation.rawValue) {
                let f = try fixture()
                try await verifyWriteFailure(operation, sourceBase: f.source, targetBase: f.target, reason: EFBIG,
                                             calls: withoutClones) {
                    try self.limitFileSize(to: 1_024 * 1_024)
                }
            }
        }
    }

    func testWriteErrorPreservesAFileThatReplacedItsOutput() async throws {
        for inFolder in [true, false] {
            try await inKillableProcess("\(inFolder)") {
                let f = try fixture()
                let folder = f.source.appendingPathComponent("folder")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let large = folder.appendingPathComponent("large.bin")
                try randomData(4 * 1_024 * 1_024).write(to: large)
                let output = f.target.appendingPathComponent(inFolder ? "folder/large.bin" : "large.bin")
                let once = OnceFlag()
                try limitFileSize(to: 1_024 * 1_024)
                let history = OperationHistory()
                let failure = try await copyFailure([inFolder ? folder : large], to: f.target, history: history,
                                                    calls: withoutClones, progress: { value in
                    guard (value.completedBytes ?? 0) > 0, once.claim() else { return }
                    replaceFile(at: output, with: "foreign", temporary: f.root)
                })
                XCTAssertEqual(try? String(contentsOf: output, encoding: .utf8), "foreign",
                               "The copy deleted a file it did not create (in folder: \(inFolder))")
                XCTAssertEqual(failure?.wasCancellation, false)
                XCTAssertEqual(failure?.disposition, .partialUncertain)
                XCTAssertTrue(failure?.localizedDescription.contains(String(cString: strerror(EFBIG))) == true,
                              failure?.localizedDescription ?? "")
            }
        }
    }

    // MARK: Helpers

    /// Affects the whole process, so it is only ever called in the child process.
    private func limitFileSize(to bytes: rlim_t) throws {
        signal(SIGXFSZ, SIG_IGN)
        var limit = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw POSIXError(.EIO) }
        limit.rlim_cur = bytes
        guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw POSIXError(.EIO) }
    }

    private func skipIfRoot() throws {
        try XCTSkipIf(geteuid() == 0, "root can read files without permission")
    }

    private func fixture() throws -> (root: URL, source: URL, target: URL) {
        let root = fixtureParent.appendingPathComponent("RCCopyFailure-\(UUID())")
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { removeFixture(root) }
        return (root, source, target)
    }

    private func writeOld(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Interference.oldDate], ofItemAtPath: url.path)
    }

    private func textFiles(in directory: URL) throws -> [String: String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return try Dictionary(uniqueKeysWithValues: names.map {
            ($0, try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8))
        })
    }

    /// Bytes, because Swift strings are equal in any Unicode form.
    private func exactNames(in directory: String, prefix: [UInt8] = []) -> Set<[UInt8]> {
        guard let stream = opendir(directory) else { return [] }
        defer { closedir(stream) }
        var result: Set<[UInt8]> = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }
            let path = prefix + Array(name.utf8)
            result.insert(path)
            if entry.pointee.d_type == DT_DIR {
                result.formUnion(exactNames(in: directory + "/" + name, prefix: path + Array("/".utf8)))
            }
        }
        return result
    }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}

/// Opt-in: `bash scripts/test-disk-images.sh` attaches the images and sets the variable.
/// The script owns the images. These tests only write inside a verified small volume.
@MainActor
class DiskImageTestCase: XCTestCase {
    func temporarySource() throws -> URL {
        let root = fixtureParent.appendingPathComponent("RCCopyFailure-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(root) }
        return root
    }

    /// Returns the mount point only if it really is a separate, small volume.
    func mountPoint(_ name: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["RC_DISK_IMAGE_TESTS"], !path.isEmpty else {
            throw XCTSkip("Run bash scripts/test-disk-images.sh")
        }
        let parent = URL(fileURLWithPath: path, isDirectory: true)
        let mount = parent.appendingPathComponent(name, isDirectory: true)
        try requireSmallVolume(mount)
        return mount
    }

    private func requireSmallVolume(_ mount: URL) throws {
        var info = stat(), parentInfo = stat(), volume = statfs()
        guard lstat(mount.path, &info) == 0, lstat(mount.deletingLastPathComponent().path, &parentInfo) == 0,
              info.st_dev != parentInfo.st_dev, statfs(mount.path, &volume) == 0,
              UInt64(volume.f_blocks) * UInt64(volume.f_bsize) < 128 * 1_024 * 1_024 else {
            throw NSError(domain: "DiskImageCopyTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "\(mount.path) is not a small disk image. Nothing was written."])
        }
    }

    func resetVolume(_ mount: URL) throws {
        try requireSmallVolume(mount)
        for name in ["RCFiller", "RCCopyFailure", "RCCopyFailureJournal"] {
            let item = mount.appendingPathComponent(name)
            removeFixture(item)
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.path))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: mount.path)
        XCTAssertEqual(names.filter { $0.contains("range-commander") || $0.contains("RCCopyFailure") }, [])
    }

    func fill(_ mount: URL, filler: URL, leaving room: Int) throws {
        try requireSmallVolume(mount)
        let reserve = mount.appendingPathComponent("RCCopyFailure/reserve")
        if room > 0 { try Data(count: room).write(to: reserve) }
        try FileManager.default.createDirectory(at: filler, withIntermediateDirectories: false)
        // After one failed write, exFAT refuses smaller writes to the same file too.
        for (index, size) in [1_024 * 1_024, 4_096, 512, 4_096, 512].enumerated() {
            let file = filler.appendingPathComponent("\(index)")
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else {
                XCTAssertEqual(errno, ENOSPC)
                break
            }
            let block = [UInt8](repeating: 0x46, count: size)
            var volume = statfs()
            guard fstatfs(descriptor, &volume) == 0 else { throw POSIXError(.EIO) }
            var remaining = Int(volume.f_blocks) * Int(volume.f_bsize) / size
            while remaining > 0, write(descriptor, block, size) == size { remaining -= 1 }
            // exFAT may report the full disk only here. The filler just has to use the space.
            if fsync(descriptor) != 0 { XCTAssertEqual(errno, ENOSPC) }
            close(descriptor)
        }
        try requireNoRoom(mount)
        if room > 0 { XCTAssertEqual(unlink(reserve.path), 0) }
    }

    /// APFS reports free space that it cannot use, so only a real write proves a full volume.
    /// exFAT may accept the write and report the full disk only when it is flushed.
    private func requireNoRoom(_ mount: URL) throws {
        let file = mount.appendingPathComponent("RCCopyFailure/no-room")
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return XCTAssertEqual(errno, ENOSPC, "The volume is not full") }
        let block = [UInt8](repeating: 0x46, count: 4_096)
        let stored = write(descriptor, block, block.count) == block.count && fsync(descriptor) == 0
        XCTAssertTrue(!stored && errno == ENOSPC, "The volume is not full")
        close(descriptor)
        XCTAssertEqual(unlink(file.path), 0)
    }
}

@MainActor
final class DiskImageCopyTests: DiskImageTestCase {
    private enum Volume: String, CaseIterable { case apfs, exfat, fat32, hfs }

    func testFullAPFSEndsEveryCopy() async throws { try await verifyFull(.apfs) }
    func testFullExFATEndsEveryCopy() async throws { try await verifyFull(.exfat) }
    func testFullFAT32EndsEveryCopy() async throws { try await verifyFull(.fat32) }
    func testFullHFSPlusEndsEveryCopy() async throws { try await verifyFull(.hfs) }

    private func verifyFull(_ volume: Volume) async throws {
        var scenario = 0
        for operation in CopyScenario.allCases {
            // With no room at all, even the first directory or byte cannot be written.
            for room in operation == .emptyFolder ? [0] : [2 * 1_024 * 1_024, 0] {
                scenario += 1
                // After a full disk, exFAT keeps wrong free space until it is mounted again,
                // so each scenario needs its own image.
                let mount = try mountPoint(volume == .exfat ? "exfat\(scenario)" : volume.rawValue)
                let base = mount.appendingPathComponent("RCCopyFailure")
                let filler = mount.appendingPathComponent("RCFiller")
                if !isKillableChild { try resetVolume(mount) }
                try await inKillableProcess("\(volume) \(operation) \(room)", limit: 10) {
                    let source = try temporarySource()
                    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
                    try await verifyWriteFailure(operation, sourceBase: source, targetBase: base, reason: ENOSPC,
                                                 namesFile: room > 0) {
                        try self.fill(mount, filler: filler, leaving: room)
                    }
                }
                if !isKillableChild { try resetVolume(mount) }
            }
        }
    }

    func testCancelDuringCopyCleansUpOnEveryVolume() async throws {
        for volume in Volume.allCases {
            let mount = try mountPoint(volume.rawValue)
            for operation in CopyScenario.allCases where operation != .emptyFolder {
                if !isKillableChild { try resetVolume(mount) }
                try await inKillableProcess("\(volume) \(operation)") {
                    let source = try temporarySource()
                    let base = mount.appendingPathComponent("RCCopyFailure")
                    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
                    try await verifyCancellation(operation, sourceBase: source, targetBase: base)
                }
                if !isKillableChild { try resetVolume(mount) }
            }
        }
    }

    func testNameCollisionOnCaseInsensitiveVolumeNamesTheItem() async throws {
        let sensitive = try mountPoint("case"), target = try mountPoint("apfs")
        XCTAssertEqual(pathconf(sensitive.path, _PC_CASE_SENSITIVE), 1)
        XCTAssertEqual(pathconf(target.path, _PC_CASE_SENSITIVE), 0)
        for (pair, contents) in [(["File.txt", "file.txt"], "contents"), (["File.txt", "file.txt"], ""),
                                 (["Folder", "folder"], "contents"), (["Link", "link"], "")] {
            try resetVolume(sensitive)
            try resetVolume(target)
            let folder = sensitive.appendingPathComponent("RCCopyFailure/source")
            let base = target.appendingPathComponent("RCCopyFailure")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            for name in pair {
                let item = folder.appendingPathComponent(name)
                if name.hasSuffix(".txt") { try Data(contents.utf8).write(to: item) }
                else if name.lowercased() == "link" {
                    try FileManager.default.createSymbolicLink(atPath: item.path, withDestinationPath: "missing-\(name)")
                } else {
                    try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                    try Data(name.utf8).write(to: item.appendingPathComponent("\(name)-child.txt"))
                }
            }
            let before = try treeDescription(folder)
            let history = OperationHistory()
            let failure = try await copyFailure([folder], to: base, history: history)
            XCTAssertEqual(failure?.disposition, .clean)
            let message = failure?.localizedDescription ?? ""
            XCTAssertTrue(pair.contains { message.hasSuffix($0) || message.contains("\($0):") }, message)
            XCTAssertEqual(try treeDescription(base), [:])
            XCTAssertEqual(try treeDescription(folder), before)
            XCTAssertFalse(history.canUndo)
        }
        try resetVolume(sensitive)
        try resetVolume(target)
    }

    /// Guards existing behaviour: attributes a volume cannot store do not fail a copy with data.
    func testCopyWithExtendedAttributesStillSucceedsOnEveryVolume() async throws {
        for volume in Volume.allCases {
            let mount = try mountPoint(volume.rawValue)
            try resetVolume(mount)
            let base = mount.appendingPathComponent("RCCopyFailure")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let folder = try temporarySource().appendingPathComponent("folder")
            let nested = folder.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let files = [folder.appendingPathComponent("plain.txt"), nested.appendingPathComponent("fork.txt"),
                         nested.appendingPathComponent("empty.txt")]
            for (file, text) in zip(files, ["plain", "fork", ""]) { try Data(text.utf8).write(to: file) }
            for item in files + [nested] {
                XCTAssertEqual(setxattr(item.path, "com.example.range-commander", "value", 5, 0, 0), 0)
            }
            // exFAT and FAT reject this malformed resource fork with EINVAL.
            XCTAssertEqual(setxattr(files[1].path, XATTR_RESOURCEFORK_NAME, "RESOURCE", 8, 0, 0), 0)

            let history = OperationHistory()
            let results = try await SafeFileOperations(history: history).copyAsync(
                [folder], to: base, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTAssertEqual(results.map(\.outcome), [.copied], "\(volume)")
            for file in files {
                let copy = base.appendingPathComponent("folder")
                    .appendingPathComponent(file.path.replacingOccurrences(of: folder.path + "/", with: ""))
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: file), "\(volume)")
                var value = [UInt8](repeating: 0, count: 16)
                XCTAssertEqual(getxattr(copy.path, "com.example.range-commander", &value, 16, 0, 0), 5, "\(volume)")
            }
            try history.undo()
            XCTAssertEqual(try treeDescription(base), [:], "\(volume)")
            try resetVolume(mount)
        }
    }

    /// exFAT, FAT and HFS+ list accented names decomposed. exFAT finds both forms of a name but
    /// removes an item only by the form that created it. Neither may fail a complete copy or
    /// leave a part of a failed one behind.
    func testAccentedNamesAreCopiedAndCleanedUpOnEveryVolume() async throws {
        // POSIX calls keep these exact bytes. Foundation may convert them.
        let names = ["žluťoučký kůň.txt".precomposedStringWithCanonicalMapping,
                     "ďábelské ódy.txt".decomposedStringWithCanonicalMapping]
        let subfolders = ["příliš".precomposedStringWithCanonicalMapping,
                          "úpěl".decomposedStringWithCanonicalMapping]
        for volume in Volume.allCases {
            let mount = try mountPoint(volume.rawValue)
            try resetVolume(mount)
            let base = mount.appendingPathComponent("RCCopyFailure")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let rootName = "složka".precomposedStringWithCanonicalMapping
            let root = try temporarySource().path + "/" + rootName, copy = base.path + "/" + rootName
            let folders = [""] + subfolders.map { "/" + $0 }
            for folder in folders {
                XCTAssertEqual(mkdir(root + folder, 0o755), 0)
                for name in names {
                    let descriptor = open(root + folder + "/" + name, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                    XCTAssertEqual(write(descriptor, "data", 4), 4)
                    close(descriptor)
                }
            }
            func removeCopy() {
                func remove(_ name: String, in parent: String, _ call: (String) -> Int32) {
                    if call(parent + "/" + name.precomposedStringWithCanonicalMapping) != 0 {
                        _ = call(parent + "/" + name.decomposedStringWithCanonicalMapping)
                    }
                }
                for folder in folders { for name in names { remove(name, in: copy + folder) { unlink($0) } } }
                for subfolder in subfolders { remove(subfolder, in: copy) { removeEmptyFolder($0) } }
                remove(rootName, in: base.path) { removeEmptyFolder($0) }
            }
            // Even a failed test must not leave items that `resetVolume` cannot remove.
            defer { removeCopy() }
            let source = URL(fileURLWithPath: root, isDirectory: true)

            // Everything is copied before this failure, so the cleanup has to remove every item.
            let failure = try await copyFailure([source], to: base, history: OperationHistory(),
                                                fault: neverCommitReplacement)
            XCTAssertEqual(failure?.disposition, .clean, "\(volume): \(failure?.localizedDescription ?? "no error")")
            XCTAssertEqual(try treeDescription(base), [:], "\(volume)")
            removeCopy()

            let results = try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [source], to: base, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTAssertEqual(results.map(\.outcome), [.copied], "\(volume)")
            for folder in folders {
                for name in names {
                    XCTAssertEqual(FileManager.default.contents(atPath: copy + folder + "/" + name), Data("data".utf8),
                                   "\(volume): \(folder)/\(name)")
                }
            }
            removeCopy()
            XCTAssertEqual(try treeDescription(base), [:], "\(volume)")
            try resetVolume(mount)
        }
    }

    /// exFAT and FAT keep extended attributes in a "._name" file that the system creates with
    /// the item. Listing a folder also returns these files, so their copies already exist.
    func testAttributeFilesOnExFATAndFATDoNotStopACopy() async throws {
        // In Swift, a combining mark after "._" or "/" is a part of the same Character.
        let names = ["file.txt", "\u{301}file.txt"]
        for volume in [Volume.exfat, .fat32] {
            let mount = try mountPoint(volume.rawValue)
            try resetVolume(mount)
            let base = mount.appendingPathComponent("RCCopyFailure")
            let folder = base.appendingPathComponent("source/folder"), target = base.appendingPathComponent("target")
            let nested = folder.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            for contents in ["contents", ""] {
                for name in names {
                    let path = nested.path + "/" + name
                    let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                    XCTAssertEqual(write(descriptor, contents, contents.utf8.count), contents.utf8.count)
                    close(descriptor)
                    XCTAssertEqual(setxattr(path, "com.example.range-commander", "value", 5, 0, 0), 0)
                    XCTAssertEqual(access(nested.path + "/._" + name, F_OK), 0)
                }
                XCTAssertEqual(setxattr(nested.path, "com.example.range-commander", "value", 5, 0, 0), 0)

                let history = OperationHistory()
                let results = try await SafeFileOperations(history: history).copyAsync(
                    [folder], to: target, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
                XCTAssertEqual(results.map(\.outcome), [.copied], "\(volume)")
                let copy = target.appendingPathComponent("folder/nested").path
                for item in names.map({ copy + "/" + $0 }) + [copy] {
                    var value = [UInt8](repeating: 0, count: 16)
                    XCTAssertEqual(getxattr(item, "com.example.range-commander", &value, 16, 0, 0), 5, "\(volume)")
                }
                for name in names {
                    XCTAssertEqual(FileManager.default.contents(atPath: copy + "/" + name), Data(contents.utf8), "\(volume)")
                }
                try history.undo()
                XCTAssertEqual(try treeDescription(target), [:], "\(volume)")
            }
            try resetVolume(mount)
        }
    }

    /// On a Mac volume "._name" can be an ordinary file. exFAT may need that name for attributes.
    func testOrdinaryFileNamedLikeAnAttributeFileIsNeverLost() async throws {
        for volume in [Volume.exfat, .fat32] {
            let mount = try mountPoint(volume.rawValue)
            try resetVolume(mount)
            let base = mount.appendingPathComponent("RCCopyFailure")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let folder = try temporarySource().appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            // Directory order is not alphabetical, so several pairs cover both orders.
            for index in 0..<8 {
                let file = folder.appendingPathComponent("\(index).txt")
                try Data("file".utf8).write(to: file)
                XCTAssertEqual(setxattr(file.path, "com.example.range-commander", "value", 5, 0, 0), 0)
                try Data("my own notes \(index)".utf8).write(to: folder.appendingPathComponent("._\(index).txt"))
            }
            let before = try treeDescription(folder)
            let history = OperationHistory()
            let failure = try await copyFailure([folder], to: base, history: history)
            XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "")
            XCTAssertTrue(failure?.localizedDescription.contains("._") == true, failure?.localizedDescription ?? "")
            XCTAssertEqual(try treeDescription(base), [:], "\(volume)")
            XCTAssertEqual(try treeDescription(folder), before)
            XCTAssertFalse(history.canUndo)
            try resetVolume(mount)
        }
    }

    /// On the startup disk, the journal is on the same full volume as the mirrored folder.
    func testMirrorRollsBackWhenItsJournalIsOnTheFullVolume() async throws {
        let mount = try mountPoint("apfs")
        for room in [2 * 1_024 * 1_024, 0] {
            if !isKillableChild { try resetVolume(mount) }
            try await inKillableProcess("\(room)") {
                let base = mount.appendingPathComponent("RCCopyFailure")
                let journal = mount.appendingPathComponent("RCCopyFailureJournal")
                for directory in [base, journal] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                }
                try await verifyWriteFailure(.mirror, sourceBase: temporarySource(), targetBase: base, reason: ENOSPC,
                                             namesFile: room > 0, journalBase: journal) {
                    try self.fill(mount, filler: mount.appendingPathComponent("RCFiller"), leaving: room)
                }
            }
            if !isKillableChild { try resetVolume(mount) }
        }
    }

    // MARK: Clones and sparse copies. Every copy has a Trash that always fails.

    private let mebibyte = 1_024 * 1_024

    func testClonesUseNoSpaceAndCanBeUndone() async throws {
        for name in ["apfs", "case"] {
            let mount = try mountPoint(name)
            let (source, target) = try makeFolders(on: mount)
            let file = source.appendingPathComponent("dense.bin"), copy = target.appendingPathComponent("dense.bin")
            try randomData(4 * mebibyte).write(to: file)
            makeOld(file)
            for forced in [nil, ENOTSUP] as [Int32?] {
                let log = CloneLog(forced), history = OperationHistory()
                let before = try settledFreeSpace(flushing: file)
                try await copyFile(file, to: target, log, history)
                let used = before - (try settledFreeSpace(flushing: copy))
                if forced == nil {
                    XCTAssertEqual(log.codes, [0], name)
                    XCTAssertEqual(cloneID(copy), cloneID(file), name)
                    XCTAssertLessThan(used, mebibyte, name)
                } else {
                    XCTAssertNotEqual(cloneID(copy), cloneID(file), name)
                    XCTAssertEqual(Double(used), Double(4 * mebibyte), accuracy: Double(mebibyte / 2), name)
                }
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: file), name)
                try history.undo()
                XCTAssertEqual(try listedNames(atPath: target.path), [], name)
            }
            try resetVolume(mount)
        }
    }

    func testCloneToAnotherVolumeBecomesAnOrdinaryCopy() async throws {
        for (first, second) in [("apfs", "case"), ("case", "apfs")] {
            let mounts = [try mountPoint(first), try mountPoint(second)]
            let (source, _) = try makeFolders(on: mounts[0]), (_, target) = try makeFolders(on: mounts[1])
            let file = source.appendingPathComponent("file.bin"), log = CloneLog(), history = OperationHistory()
            try randomData(mebibyte).write(to: file)
            makeOld(file)
            // With another group, the clone would not even be tried.
            var info = stat(), folder = stat()
            XCTAssertEqual(stat(file.path, &info) + stat(target.path, &folder), 0)
            if info.st_gid != folder.st_gid { XCTAssertEqual(chown(file.path, uid_t.max, folder.st_gid), 0) }
            try await copyFile(file, to: target, log, history)
            XCTAssertEqual(log.codes, [EXDEV])
            XCTAssertEqual(try listedNames(atPath: target.path), ["file.bin"])
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file.bin")), try Data(contentsOf: file))
            try history.undo()
            XCTAssertEqual(try listedNames(atPath: target.path), [])
            for mount in mounts { try resetVolume(mount) }
        }
    }

    /// These volumes have neither clones nor holes.
    func testOtherVolumesGetCompleteCopies() async throws {
        for volume in Volume.allCases where volume != .apfs {
            let mount = try mountPoint(volume.rawValue)
            let (source, target) = try makeFolders(on: mount)
            let file = source.appendingPathComponent("file.bin")
            let sparse = try temporarySource().appendingPathComponent("sparse.bin")
            try randomData(mebibyte).write(to: file)
            try makeSparseFile(sparse, size: 2 * mebibyte, holes: [(mebibyte / 2, mebibyte)])
            XCTAssertLessThan(try allocatedBytes(sparse), 2 * mebibyte)
            for item in [file, sparse] {
                let log = CloneLog(), history = OperationHistory()
                let copy = target.appendingPathComponent(item.lastPathComponent)
                try await copyFile(item, to: target, log, history)
                let contents = try Data(contentsOf: copy)
                XCTAssertEqual(contents, try Data(contentsOf: item), "\(volume)")
                XCTAssertGreaterThanOrEqual(try allocatedBytes(copy), contents.count, "\(volume)")
                XCTAssertFalse(log.codes.contains(0), "\(volume)")
                try history.undo()
                XCTAssertEqual(try treeDescription(target), [:], "\(volume)")
            }
            try resetVolume(mount)
        }
    }

    /// A sparse copy needs room for the whole file and a reserve, 64 MiB on this volume.
    func testSparseCopyKeepsAReserveOfFreeSpace() async throws {
        let mount = try mountPoint("apfs-large")
        if !isKillableChild { try resetVolume(mount) }
        try await inKillableProcess(limit: 40) {
            let size = 16 * mebibyte, needed = size + 64 * mebibyte
            let file = try temporarySource().appendingPathComponent("sparse.bin")
            try makeSparseFile(file, size: size, holes: [(4 * mebibyte, 10 * mebibyte)])
            let base = mount.appendingPathComponent("RCCopyFailure"), filler = mount.appendingPathComponent("RCFiller")
            for folder in [base, filler] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            let copy = base.appendingPathComponent("sparse.bin"), contents = try Data(contentsOf: file)

            // Just enough: no hole is filled, and there is no false error.
            let own = filler.appendingPathComponent("own")
            try Data(repeating: 1, count: mebibyte).write(to: own)
            _ = try useSpace(in: filler, flushing: own, leaving: needed + mebibyte)
            var history = OperationHistory()
            try await copyFile(file, to: base, CloneLog(), history)
            XCTAssertEqual(try Data(contentsOf: copy), contents)
            XCTAssertLessThan(try allocatedBytes(copy), 7 * mebibyte, "The holes were filled")
            try history.undo()

            // Not enough: a full copy.
            let more = try useSpace(in: filler, flushing: own, leaving: needed - mebibyte)
            history = OperationHistory()
            try await copyFile(file, to: base, CloneLog(), history)
            XCTAssertEqual(try Data(contentsOf: copy), contents)
            XCTAssertGreaterThanOrEqual(try allocatedBytes(copy), size, "The copy is sparse")
            try history.undo()
            for item in more { XCTAssertEqual(unlink(item.path), 0) }

            // Enough, but then another app writes. The copy stops while there is still room to delete.
            _ = try useSpace(in: filler, flushing: own, leaving: needed + mebibyte)
            history = OperationHistory()
            let once = OnceFlag(), writer = SpaceWriter(), limit = 30 * mebibyte
            let failure = try await copyFailure([file], to: base, history: history, calls: CloneLog().calls, progress: { value in
                guard (value.completedBytes ?? 0) > 0, once.claim() else { return }
                writer.result = Result { try useSpace(in: filler, flushing: own, leaving: limit) }
            })
            XCTAssertFalse(try XCTUnwrap(writer.result, "The copy reported no progress").get().isEmpty)
            assertClean(failure, naming: "sparse.bin", reason: ENOSPC, target: base, history: history)
            func unified(_ text: String?) -> String? { text?.replacingOccurrences(of: "/private/var/", with: "/var/") }
            XCTAssertEqual(unified(failure?.localizedDescription),
                           unified(FileManagerError.writeFailed(copy, ENOSPC).localizedDescription))
            XCTAssertEqual(unlink(own.path), 0)
            let descriptor = open(own.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            XCTAssertEqual(write(descriptor, [UInt8](repeating: 2, count: 4_096), 4_096), 4_096)
            XCTAssertEqual(fsync(descriptor), 0)
            close(descriptor)
        }
        if !isKillableChild { try resetVolume(mount) }
    }

    private func makeFolders(on mount: URL) throws -> (source: URL, target: URL) {
        try resetVolume(mount)
        let folders = ["source", "target"].map { mount.appendingPathComponent("RCCopyFailure/\($0)") }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return (folders[0], folders[1])
    }

    /// The destination is always free, and a collision would only cancel.
    private func copyFile(_ file: URL, to target: URL, _ log: CloneLog, _ history: OperationHistory) async throws {
        let results = try await SafeFileOperations(history: history, calls: log.calls).copyAsync(
            [file], to: target, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
        XCTAssertEqual(results.map(\.outcome), [.copied])
    }
}

/// Calls the real clone, or returns the given code, and remembers the results.
private final class CloneLog: @unchecked Sendable {
    private let lock = NSLock(), forced: Int32?
    private var storage: [Int32] = []
    var codes: [Int32] { lock.withLock { storage } }

    init(_ forced: Int32? = nil) { self.forced = forced }

    var calls: FileOperationCalls {
        let real = FileOperationCalls().clone
        return FileOperationCalls(clone: { [self] source, folder, name in
            let code = forced ?? real(source, folder, name)
            lock.withLock { storage.append(code) }
            return code
        }, trash: { _ in throw POSIXError(.EPERM) })
    }
}

private final class SpaceWriter: @unchecked Sendable { var result: Result<[URL], Error>? }

/// The free space after the file is really on the disk. Throws unless the volume is small.
private func freeSpace(flushing descriptor: Int32) throws -> Int {
    var volume = statfs()
    guard fstatfs(descriptor, &volume) == 0,
          UInt64(volume.f_blocks) * UInt64(volume.f_bsize) < 128 * 1_024 * 1_024,
          fsync(descriptor) == 0, fcntl(descriptor, F_FULLFSYNC) != -1,
          fstatfs(descriptor, &volume) == 0 else { throw POSIXError(.EIO) }
    return Int(volume.f_bavail) * Int(volume.f_bsize)
}

/// Removed files may free their space a little later.
private func settledFreeSpace(flushing file: URL) throws -> Int {
    let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW)
    defer { close(descriptor) }
    var space = try freeSpace(flushing: descriptor)
    for _ in 0..<20 {
        usleep(100_000)
        let next = try freeSpace(flushing: descriptor)
        if next == space { break }
        space = next
    }
    return space
}

/// Writes small files to a small volume until about this much space is left, and returns them.
/// `file` is any file on that volume.
private func useSpace(in folder: URL, flushing file: URL, leaving target: Int) throws -> [URL] {
    var space = try settledFreeSpace(flushing: file), files: [URL] = []
    while space - target >= 256 * 1_024, files.count < 40 {
        let item = folder.appendingPathComponent(UUID().uuidString)
        let descriptor = open(item.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        defer { close(descriptor) }
        // Throws before anything is written if this is not a small volume.
        _ = try freeSpace(flushing: descriptor)
        files.append(item)
        let block = [UInt8](repeating: 0x46, count: min(space - target, 4 * 1_024 * 1_024) / 4_096 * 4_096)
        guard write(descriptor, block, block.count) == block.count else { throw POSIXError(.ENOSPC) }
        space = try freeSpace(flushing: descriptor)
    }
    guard abs(space - target) <= 512 * 1_024 else {
        throw NSError(domain: "DiskImageCopyTests", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "\(space) bytes are free instead of about \(target)"])
    }
    return files
}

// MARK: - Scenarios shared by the file size limit and the full disk images

private enum CopyScenario: String, CaseIterable { case file, folder, emptyFolder, replace, comparison, mirror }

private struct ScenarioFixture {
    let left: URL
    let right: URL
    let journal: FolderMirrorJournalStore
    let sources: [URL]
    let failingName: String

    /// `left` holds the sources and `right` (on the tested volume) already has contents.
    init(_ operation: CopyScenario, sourceBase: URL, targetBase: URL, journalBase: URL? = nil) throws {
        left = sourceBase.appendingPathComponent("left")
        right = targetBase.appendingPathComponent("right")
        journal = try FolderMirrorJournalStore(directory: (journalBase ?? sourceBase).appendingPathComponent("journal"))
        let folder = left.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        failingName = "large.bin"
        // A comparison publishes files with atomic renames that not every volume supports (#164).
        // Without them it cannot finish any file, so there the failing file must be the first one.
        let volume = try right.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey, .volumeSupportsSwapRenamingKey])
        let canAdd = operation != .comparison || volume.volumeSupportsExclusiveRenaming == true
        let canReplace = operation != .comparison || volume.volumeSupportsSwapRenaming == true
        switch operation {
        case .emptyFolder:
            // Enough names that the directory cannot fit on a full volume.
            for index in 0..<2_000 {
                try Data().write(to: folder.appendingPathComponent("\(index)-" + String(repeating: "x", count: 150)))
            }
            sources = [folder]
        case .file, .replace:
            sources = [left.appendingPathComponent(failingName)]
        case .folder, .comparison, .mirror:
            sources = [folder]
            if canAdd { try Data("small".utf8).write(to: folder.appendingPathComponent("a-small.txt")) }
        }
        if operation != .emptyFolder {
            let large = (operation == .file || operation == .replace ? left : folder).appendingPathComponent(failingName)
            try randomData(6 * 1_024 * 1_024).write(to: large)
        }
        try Data("keep this content".utf8).write(to: right.appendingPathComponent("keep.txt"))
        switch operation {
        case .replace:
            try Data("existing".utf8).write(to: right.appendingPathComponent(failingName))
        case .comparison, .mirror:
            if canReplace {
                try Data("new version".utf8).write(to: left.appendingPathComponent("a-changed.txt"))
                try Data("existing".utf8).write(to: right.appendingPathComponent("a-changed.txt"))
            }
            try Data("extra".utf8).write(to: right.appendingPathComponent("extra.txt"))
        case .file, .folder, .emptyFolder: break
        }
    }
}

/// Runs the operation and returns its error. Never reaches the Trash: replacements stop at a
/// fault (copy) or a cancellation (comparison) even if every file is copied, and mirroring
/// moves replaced items aside on the same volume instead.
@MainActor
private func runScenario(_ operation: CopyScenario, _ fixture: ScenarioFixture, history: OperationHistory,
                         calls: FileOperationCalls = FileOperationCalls(),
                         progress: @escaping @Sendable (FileOperationProgress) -> Void) async throws -> Error? {
    let left = fixture.left, right = fixture.right
    switch operation {
    case .file, .folder, .emptyFolder, .replace:
        return try await copyFailure(fixture.sources, to: right, history: history,
                                     fault: operation == .replace ? neverCommitReplacement : nil,
                                     choice: operation == .replace ? .replace : .cancel, calls: calls, progress: progress)
    case .comparison, .mirror:
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
                                                includeHiddenEntries: true, compareFileContents: true)
        let result = try await FolderComparisonService().compare(snapshot)
        let plan = operation == .mirror
            ? try FolderCopyService().makeMirrorPlan(from: result, direction: .leftToRight)
            : try FolderCopyService().makeUpdatePlan(from: result, direction: .leftToRight)
        let journal = fixture.journal
        let task = Task.detached {
            _ = try await FolderCopyReceipt.execute(plan, progress: { value in
                progress(value)
                // Replaced originals go to the Trash only after the last file.
                if operation == .comparison, value.completed == value.total { withUnsafeCurrentTask { $0?.cancel() } }
            }, resolveConflict: { _, _ in .init(choice: .replace) }, mirrorJournalStore: journal)
        }
        do {
            try await task.value
            XCTFail("A failed \(operation) was reported as complete")
            return nil
        } catch {
            XCTAssertEqual(try journal.active(), [], "The mirror rollback did not finish")
            return error
        }
    }
}

@MainActor
private func verifyWriteFailure(_ operation: CopyScenario, sourceBase: URL, targetBase: URL, reason: Int32,
                                namesFile: Bool = true, journalBase: URL? = nil,
                                calls: FileOperationCalls = FileOperationCalls(), breakWrites: () throws -> Void) async throws {
    let fixture = try ScenarioFixture(operation, sourceBase: sourceBase, targetBase: targetBase, journalBase: journalBase)
    let source = try treeDescription(fixture.left), target = try treeDescription(targetBase)
    try breakWrites()
    let history = OperationHistory()
    let error = try await runScenario(operation, fixture, history: history, calls: calls) { _ in }
    let message = error?.localizedDescription ?? "no error"
    XCTAssertTrue(message.contains(String(cString: strerror(reason))), "\(operation): \(message)")
    if namesFile, operation != .emptyFolder { XCTAssertTrue(message.contains(fixture.failingName), "\(operation): \(message)") }
    XCTAssertFalse(error is CancellationError, "\(operation)")
    if let failure = error as? LocalCopyExecutionFailure {
        XCTAssertEqual(failure.disposition, .clean, "\(operation): \(message)")
        XCTAssertFalse(failure.wasCancellation, "\(operation)")
    }
    XCTAssertEqual(try treeDescription(targetBase), target, "\(operation) changed the target or left something behind")
    XCTAssertEqual(try treeDescription(fixture.left), source, "\(operation) changed the source")
    XCTAssertFalse(history.canUndo)
}

@MainActor
private func verifyCancellation(_ operation: CopyScenario, sourceBase: URL, targetBase: URL) async throws {
    let fixture = try ScenarioFixture(operation, sourceBase: sourceBase, targetBase: targetBase)
    let source = try treeDescription(fixture.left), target = try treeDescription(targetBase)
    let history = OperationHistory()
    let inFlight = OnceFlag()
    let error = try await runScenario(operation, fixture, history: history) { value in
        // Only a partly copied large file proves that the copy is still in flight.
        guard let bytes = value.completedBytes, let total = value.totalBytes,
              bytes > 64 * 1_024, bytes < total, inFlight.claim() else { return }
        withUnsafeCurrentTask { $0?.cancel() }
    }
    XCTAssertTrue(inFlight.isClaimed, "\(operation): the copy was never cancelled in flight")
    if let failure = error as? LocalCopyExecutionFailure {
        XCTAssertTrue(failure.wasCancellation, "\(operation): \(failure.localizedDescription)")
        XCTAssertEqual(failure.disposition, .clean, "\(operation): \(failure.localizedDescription)")
    } else {
        XCTAssertTrue(error is CancellationError, "\(operation): \(error.map { "\($0)" } ?? "no error")")
    }
    XCTAssertEqual(try treeDescription(targetBase), target, "\(operation) left something behind")
    XCTAssertEqual(try treeDescription(fixture.left), source)
    XCTAssertFalse(history.canUndo)
}

// MARK: - Support

private struct NeverCommit: Error {}

/// A committed replacement moves the original to the real Trash. This always stops before
/// that, whether or not the copy itself failed.
private let neverCommitReplacement: @Sendable (String, URL, URL) throws -> Void = { _, _, _ in throw NeverCommit() }

/// For tests of a copy that writes its data. Cloning a file writes none, so it cannot fail, be
/// cancelled or report progress in the middle of it. The other calls are the real ones.
let withoutClones = FileOperationCalls(clone: { _, _, _ in ENOTSUP })

/// The identity-bound call that a regular F5 copy makes.
@MainActor
private func copyFailure(_ sources: [URL], to target: URL, history: OperationHistory,
                         fault: (@Sendable (String, URL, URL) throws -> Void)? = nil,
                         choice: CopyConflictChoice = .cancel, calls: FileOperationCalls = FileOperationCalls(),
                         progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in },
                         file: StaticString = #filePath, line: UInt = #line) async throws -> LocalCopyExecutionFailure? {
    precondition(choice != .replace || fault != nil || sources.allSatisfy {
        !FileManager.default.fileExists(atPath: target.appendingPathComponent($0.lastPathComponent).path)
    }, "A replacement needs a fault that stops it before the Trash")
    do {
        let results = try await SafeFileOperations(history: history, copyFault: fault, calls: calls).copyAsync(
            sources, to: target,
            expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
            expectedTargetIdentity: try FileObjectIdentity.capture(at: target),
            progress: progress, resolveConflict: { _, _ in CopyConflictDecision(choice: choice) })
        XCTFail("An incomplete copy was reported as \(results.map(\.outcome.rawValue)); "
            + "the target has \((try? treeDescription(target).keys.sorted()) ?? [])", file: file, line: line)
        return nil
    } catch let failure as LocalCopyExecutionFailure {
        return failure
    }
}

@MainActor
private func assertClean(_ failure: LocalCopyExecutionFailure?, naming name: String, reason: Int32, target: URL,
                         expected: [String: String] = [:], history: OperationHistory,
                         file: StaticString = #filePath, line: UInt = #line) {
    let message = failure?.localizedDescription ?? "no error"
    XCTAssertTrue(message.contains(name), message, file: file, line: line)
    XCTAssertTrue(message.contains(String(cString: strerror(reason))), message, file: file, line: line)
    XCTAssertEqual(failure?.disposition, .clean, message, file: file, line: line)
    XCTAssertEqual(failure?.affectedPaths, [], file: file, line: line)
    XCTAssertEqual(failure?.wasCancellation, false, file: file, line: line)
    XCTAssertEqual(try treeDescription(target), expected, "Something was left behind", file: file, line: line)
    XCTAssertFalse(history.canUndo, file: file, line: line)
}

/// Every item below `root` with its type, mode, size and contents. Hidden files count too.
func treeDescription(_ root: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    func visit(_ directory: URL, _ prefix: String) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let item = directory.appendingPathComponent(name)
            var info = stat()
            guard lstat(item.path, &info) == 0 else { throw POSIXError(.EIO) }
            var description = String(info.st_mode, radix: 8)
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                let digest = (try? Data(contentsOf: item)).map { SHA256.hash(data: $0).description }
                description += " \(info.st_size) \(digest ?? "unreadable")"
            case S_IFDIR: try visit(item, prefix + name + "/")
            default: break
            }
            result[prefix + name] = description
        }
    }
    try visit(root, "")
    return result
}

/// Every exact name in a folder. FileManager hides all names that start with "._".
func listedNames(atPath path: String) throws -> [String] {
    func failure() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard let stream = opendir(path) else { throw failure() }
    defer { closedir(stream) }
    var result: [String] = []
    errno = 0
    while let entry = readdir(stream) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        if name != ".", name != ".." { result.append(name) }
        errno = 0
    }
    guard errno == 0 else { throw failure() }
    return result.sorted()
}

/// Calls `rmdir` only after a listing shows that nothing is left, not even a "._" file. Otherwise
/// the folder stays and the test fails. Returns zero or errno.
func removeEmptyFolder(_ path: String) -> Int32 {
    do {
        let names = try listedNames(atPath: path)
        guard names.isEmpty else {
            XCTFail("\(path) was kept, because it still contains \(names)")
            return ENOTEMPTY
        }
    } catch { return (error as? POSIXError)?.code.rawValue ?? EIO }
    return rmdir(path) == 0 ? 0 : errno
}

/// Removes a fixture even when its items are locked, protected or read-only. Never follows links.
func removeFixture(_ url: URL) { removeFixture(atPath: url.path) }

private func removeFixture(atPath path: String) {
    var info = stat()
    guard lstat(path, &info) == 0 else { return }
    let name = (path as NSString).lastPathComponent
    let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
    if !name.utf8.starts(with: "._".utf8) {
        _ = lchflags(path, 0)
        if let acl = acl_init(1) {
            _ = acl_set_link_np(path, ACL_TYPE_EXTENDED, acl)
            acl_free(UnsafeMutableRawPointer(acl))
        }
    }
    if isFolder {
        _ = chmod(path, 0o700)
        // On exFAT and FAT, removing "name" also removes its "._name", so those go last.
        let names = (try? listedNames(atPath: path)) ?? []
        for isAttributeFile in [false, true] {
            for child in names where child.utf8.starts(with: "._".utf8) == isAttributeFile {
                removeFixture(atPath: path + "/" + child)
            }
        }
    }
    func remove(_ path: String) -> Int32 {
        if isFolder { return removeEmptyFolder(path) }
        return unlink(path) == 0 ? 0 : errno
    }
    guard remove(path) == ENOENT else { return }
    // exFAT and FAT can remove an item only by the Unicode form that created its name.
    let parent = (path as NSString).deletingLastPathComponent
    for form in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping]
    where !form.utf8.elementsEqual(name.utf8) {
        if remove(parent + "/" + form) == 0 { return }
    }
}

func replaceFile(at url: URL, with text: String, temporary: URL) {
    let replacement = temporary.appendingPathComponent("replacement-\(UUID())")
    try? Data(text.utf8).write(to: replacement)
    _ = rename(replacement.path, url.path)
}

func randomData(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes)
}

func physicalPath(_ url: URL) -> String { FileDropPlanner.physicalSystemAliasURL(url).path }

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    var isClaimed: Bool { lock.withLock { claimed } }
    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}

/// Removes the first copied item while the third and last file is being copied.
private final class MissingItem: @unchecked Sendable {
    private let folder: URL
    private var callbacks = 0
    private(set) var name: String?

    init(_ folder: URL) { self.folder = folder }

    func removeFirstItemDuringLastFile() {
        callbacks += 1
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        if callbacks == 1 { name = names.first }
        guard callbacks == 3, names.count == 3, let name else { return }
        _ = unlink(folder.appendingPathComponent(name).path)
    }
}

private final class ControlBox: @unchecked Sendable {
    var control: LocalTransferControl?
}

/// Acts like another app while a folder is being copied. It runs inside the progress
/// callback, so the copy waits for it and the order is always the same.
private final class Interference: @unchecked Sendable {
    static let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
    private let root: URL, source: URL, target: URL, names: [String]
    private var dataCallbacks = 0
    private(set) var output: URL?
    private(set) var expected: [String: String] = [:]
    private(set) var error: Error?

    init(root: URL, source: URL, target: URL, names: [String]) {
        self.root = root; self.source = source; self.target = target; self.names = names
    }

    func handle(_ progress: FileOperationProgress) {
        guard progress.completed == 0, (progress.completedBytes ?? 0) > 0 else { return }
        dataCallbacks += 1
        // Three files are finished and the fourth is being copied.
        guard dataCallbacks == 4 else { return }
        do { try interfere() } catch { self.error = error }
    }

    private func interfere() throws {
        let manager = FileManager.default
        let staging = try manager.contentsOfDirectory(atPath: target.path).first { $0.hasPrefix(".range-commander-recovery-") }
        let output = (staging.map { target.appendingPathComponent($0) } ?? target)
            .appendingPathComponent(source.lastPathComponent)
        self.output = output
        let copied = Set(try manager.contentsOfDirectory(atPath: output.path))
        let finished = try copied.sorted().filter {
            try manager.attributesOfItem(atPath: output.appendingPathComponent($0).path)[.modificationDate] as? Date == Self.oldDate
        }
        guard finished.count == 3 else { throw POSIXError(.EINVAL) }
        replaceFile(at: output.appendingPathComponent(finished[0]), with: "foreign", temporary: root)
        let handle = try FileHandle(forWritingTo: output.appendingPathComponent(finished[1]))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" edited".utf8))
        try handle.close()
        try Data("saved here".utf8).write(to: output.appendingPathComponent("saved.txt"))
        expected = [finished[0]: "foreign", finished[1]: "original edited", "saved.txt": "saved here"]
        for name in names where !copied.contains(name) {
            guard chmod(source.appendingPathComponent(name).path, 0) == 0 else { throw POSIXError(.EPERM) }
        }
    }
}

extension XCTestCase {
    fileprivate static let childVariable = "RC_COPY_TEST_CHILD"
    fileprivate static let childRootVariable = "RC_COPY_TEST_CHILD_ROOT"
    var isKillableChild: Bool { ProcessInfo.processInfo.environment[Self.childVariable] != nil }
    /// A killed child cannot run its teardown, so its parent owns and removes its fixtures.
    var fixtureParent: URL {
        ProcessInfo.processInfo.environment[Self.childRootVariable].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    }

    /// Runs `body` in a child test process with a hard time limit. Task cancellation and
    /// XCTest expectations cannot stop a thread stuck inside `copyfile`; SIGKILL can.
    @MainActor
    func inKillableProcess(_ scenario: String = "", limit: TimeInterval = 15,
                           file: StaticString = #filePath, line: UInt = #line,
                           _ body: () async throws -> Void) async throws {
        let identifier = "\(name) \(scenario)"
        if let active = ProcessInfo.processInfo.environment[Self.childVariable] {
            guard active == identifier else { return }
            // Ends the child even if this parent is killed first.
            alarm(UInt32(limit) + 5)
            return try await body()
        }
        let method = try XCTUnwrap(name.split(separator: " ").last?.dropLast())
        let root = fixtureParent.appendingPathComponent("RCCopyFailure-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { removeFixture(root) }
        let log = root.appendingPathComponent("output.log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }

        let child = Process()
        let runner = CommandLine.arguments[0]
        let isDirect = (runner as NSString).lastPathComponent == "xctest"
        child.executableURL = URL(fileURLWithPath: isDirect ? runner : "/usr/bin/xcrun")
        child.arguments = (isDirect ? [] : ["xctest"])
            + ["-XCTest", "\(String(reflecting: type(of: self)))/\(method)", Bundle(for: type(of: self)).bundlePath]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") }
        environment[Self.childVariable] = identifier
        environment[Self.childRootVariable] = root.path
        child.environment = environment
        child.standardOutput = output
        child.standardError = output
        try child.run()
        let deadline = Date(timeIntervalSinceNow: limit)
        while child.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let timedOut = child.isRunning
        if timedOut { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()

        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        if timedOut {
            XCTFail("\(scenario): still running after \(Int(limit)) s, so it was killed", file: file, line: line)
        } else if child.terminationStatus != 0 || !text.contains("Executed 1 test") {
            let errors = text.split(separator: "\n").filter { $0.contains("error:") }
            XCTFail("\(scenario): " + (errors.isEmpty ? String(text.suffix(1_500)) : errors.joined(separator: "\n")),
                    file: file, line: line)
        }
    }
}
