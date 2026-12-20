import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

extension RangeCommanderTests {
    /// #207: the checksum command must accept several selected regular files.
    func testChecksumIsAvailableForSeveralSelectedFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("a.txt")
        let second = root.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id, try FileEntry(url: second).id]
        XCTAssertNil(model.checksumUnavailableReason(in: model.leftPanel))
    }

    func testChecksumIsUnavailableWhenSelectionContainsAFolder() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("a.txt")
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try Data("a".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: file).id, try FileEntry(url: folder).id]
        XCTAssertEqual(model.checksumUnavailableReason(in: model.leftPanel), L10n.string("checksum.unavailable.file"))
        model.leftPanel.selection = []
        XCTAssertEqual(model.checksumUnavailableReason(in: model.leftPanel), L10n.string("checksum.unavailable.selection"))
    }

    /// A saved list passes the system `shasum -c` and the feature's own verification.
    func testChecksumSavedListPassesShasumAndVerify() throws {
        let root = try temporaryDirectory()
        let names = ["a.txt", "name with spaces.txt", "Příliš žluťoučký kůň.txt"]
        for (index, name) in names.enumerated() {
            try Data("content \(index)\n".utf8).write(to: root.appendingPathComponent(name))
        }
        for algorithm in ChecksumAlgorithm.allCases {
            let entries = try names.map { name in
                (name: name, digest: try FileChecksumService().checksum(at: root.appendingPathComponent(name), algorithm: algorithm))
            }
            let destination = root.appendingPathComponent("checksums." + algorithm.listExtension)
            try ChecksumListWriter().write(try ChecksumListWriter.contents(of: entries), to: destination)
            XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8),
                           entries.map { "\($0.digest)  \($0.name)\n" }.joined())

            if algorithm != .md5 {
                let bits = algorithm == .sha256 ? "256" : "1"
                let (status, output) = try runShasum(["-a", bits, "-c", destination.lastPathComponent], in: root)
                XCTAssertEqual(status, 0, output)
                XCTAssertEqual(output.components(separatedBy: ": OK").count - 1, names.count, output)
            }
            let results = try ChecksumListVerifier().verify(listAt: destination)
            XCTAssertEqual(results.map(\.status), Array(repeating: .ok, count: names.count))
            XCTAssertEqual(results.map(\.name), names)
        }
    }

    func testChecksumSaveRefusesNamesShasumWouldEscape() {
        let digest = String(repeating: "a", count: 64)
        for name in ["new\nline.txt", "carriage\rreturn.txt", "back\\slash.txt", "crlf\r\n.txt", "sub/x.txt", ""] {
            XCTAssertThrowsError(try ChecksumListWriter.contents(of: [(name: name, digest: digest)])) { error in
                XCTAssertEqual(error as? ChecksumListSaveError, .unsupportedName(name))
            }
        }
    }

    func testChecksumSaveRefusesExistingDestination() throws {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent("checksums.sha256")
        let original = Data("keep me\n".utf8)
        try original.write(to: destination)

        XCTAssertThrowsError(try ChecksumListWriter.refuseExistingDestination(destination))
        XCTAssertThrowsError(try ChecksumListWriter().write(Data("new\n".utf8), to: destination)) { error in
            XCTAssertEqual(error as? ChecksumListSaveError, .destinationExists("checksums.sha256"))
        }
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["checksums.sha256"])
    }

    func testChecksumSaveRefusesSymbolicLinkDestination() throws {
        let root = try temporaryDirectory()
        let outside = try temporaryDirectory()
        let target = outside.appendingPathComponent("target.txt")
        let original = Data("target\n".utf8)
        try original.write(to: target)
        let toFile = root.appendingPathComponent("to-file.sha256")
        let dangling = root.appendingPathComponent("dangling.sha256")
        let missingTarget = outside.appendingPathComponent("missing.txt")
        try FileManager.default.createSymbolicLink(at: toFile, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missingTarget)

        for link in [toFile, dangling] {
            XCTAssertThrowsError(try ChecksumListWriter.refuseExistingDestination(link))
            XCTAssertThrowsError(try ChecksumListWriter().write(Data("new\n".utf8), to: link)) { error in
                XCTAssertEqual(error as? ChecksumListSaveError, .destinationExists(link.lastPathComponent))
            }
        }
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingTarget.path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path), missingTarget.path)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["to-file.sha256", "dangling.sha256"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["target.txt"])
    }

    /// #213: a list saved into a folder opened through a link goes to the real folder, resolved
    /// once. A link with the chosen name inside that folder is still refused and never followed.
    func testChecksumSaveIntoAFolderOpenedThroughALinkUsesTheRealFolder() throws {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: destination.path)
        let outside = try temporaryDirectory()
        let target = outside.appendingPathComponent("target.txt")
        try Data("target\n".utf8).write(to: target)

        try ChecksumListWriter().write(Data("list\n".utf8), to: alias.appendingPathComponent("checksums.sha256"))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("checksums.sha256")), Data("list\n".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), destination.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["checksums.sha256"])

        let link = destination.appendingPathComponent("linked.sha256")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try ChecksumListWriter().write(Data("new\n".utf8), to: alias.appendingPathComponent("linked.sha256"))) { error in
            XCTAssertEqual(error as? ChecksumListSaveError, .destinationExists("linked.sha256"))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("target\n".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: destination.path)), ["checksums.sha256", "linked.sha256"])
    }

    func testChecksumSaveCancellationLeavesNoFile() async throws {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent("checksums.sha256")
        let data = Data(repeating: 0x61, count: ChecksumListWriter.chunkSize * 3)
        let gate = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let task = Task.detached {
            try ChecksumListWriter(didWriteChunk: { gate.signal(); resume.wait() }).write(data, to: destination)
        }
        XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1, "The temporary file exists")
        task.cancel()
        resume.signal()
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// The sheet's Save uses the injected chooser instead of a save panel.
    func testChecksumSheetSavesThroughInjectedChooser() async throws {
        let root = try temporaryDirectory()
        let files = ["one.txt", "two.txt"].map { root.appendingPathComponent($0) }
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        let destination = root.appendingPathComponent("chosen.sha256")
        var suggested: (URL, String)?
        let model = FileChecksumSheetModel(urls: files) { folder, name in
            suggested = (folder, name)
            return destination
        }
        XCTAssertTrue(model.isBatch)
        XCTAssertFalse(model.canVerify)
        await model.calculate()
        XCTAssertEqual(model.rows.compactMap(\.digest).count, 2)
        XCTAssertTrue(model.canSave)
        model.save()
        try await waitUntil("checksum list saved") { !model.isSaving }
        XCTAssertEqual(suggested?.0.path, root.path)
        XCTAssertEqual(suggested?.1, "checksums.sha256")
        XCTAssertFalse(model.saveFailed, model.saveMessage ?? "")
        XCTAssertEqual(try ChecksumListVerifier().verify(listAt: destination).map(\.status), [.ok, .ok])

        let list = root.appendingPathComponent("LIST.SHA1")
        try Data().write(to: list)
        XCTAssertTrue(FileChecksumSheetModel(urls: [list]).canVerify)
        XCTAssertFalse(FileChecksumSheetModel(urls: [files[0]]).canVerify)
    }

    func testChecksumVerifyReportsOkMismatchAndMissing() throws {
        let root = try temporaryDirectory()
        let good = Data("good\n".utf8)
        let bad = Data("bad\n".utf8)
        try good.write(to: root.appendingPathComponent("good file.txt"))
        try bad.write(to: root.appendingPathComponent("žluťoučký.bin"))
        try good.write(to: root.appendingPathComponent("upper.txt"))
        let list = root.appendingPathComponent("list.sha256")
        try Data("""
        \(sha256Hex(good))  good file.txt
        \(sha256Hex(good)) *žluťoučký.bin
        \(sha256Hex(good).uppercased())  upper.txt\r
        \(sha256Hex(good))  gone.txt

        """.utf8).write(to: list)

        let results = try ChecksumListVerifier().verify(listAt: list)
        XCTAssertEqual(results.map(\.line), [1, 2, 3, 4])
        XCTAssertEqual(results.map(\.name), ["good file.txt", "žluťoučký.bin", "upper.txt", "gone.txt"])
        XCTAssertEqual(results.map(\.status), [.ok, .mismatch, .ok, .missing])
    }

    func testChecksumVerifyReadsBSDFormatAndAlgorithmFromExtension() throws {
        let root = try temporaryDirectory()
        let data = Data("bsd\n".utf8)
        try data.write(to: root.appendingPathComponent("a (1) = b.txt"))
        let sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let shaList = root.appendingPathComponent("LIST.SHA1")
        try Data("""
        SHA1 (a (1) = b.txt) = \(sha1)
        MD5 (a (1) = b.txt) = \(md5)
        \(sha256Hex(data))  a (1) = b.txt
        not a checksum line
        # comment

        """.utf8).write(to: shaList)
        XCTAssertEqual(try ChecksumListVerifier().verify(listAt: shaList).map(\.status),
                       [.ok, .malformed(.otherAlgorithm), .malformed(.digest), .malformed(.format), .malformed(.format)])

        let md5List = root.appendingPathComponent("list.Md5")
        try Data("MD5 (a (1) = b.txt) = \(md5)\n\(md5)  a (1) = b.txt\n".utf8).write(to: md5List)
        XCTAssertEqual(try ChecksumListVerifier().verify(listAt: md5List).map(\.status), [.ok, .ok])
    }

    /// Names that would leave the folder are refused before anything is opened: each line carries
    /// the true digest of a readable file outside, so reading it would report OK.
    func testChecksumVerifyNeverReadsOutsideTheFolder() throws {
        let root = try temporaryDirectory()
        let outside = try temporaryDirectory()
        let secret = Data("outside\n".utf8)
        let secretURL = outside.appendingPathComponent("secret.txt")
        try secret.write(to: secretURL)
        let inside = Data("inside\n".utf8)
        try inside.write(to: root.appendingPathComponent("inside.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: secretURL)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("inner-link.txt"),
                                                   withDestinationURL: root.appendingPathComponent("inside.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linkdir"), withDestinationURL: outside)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try inside.write(to: root.appendingPathComponent("sub/inside.txt"))
        let hosts = try Data(contentsOf: URL(fileURLWithPath: "/etc/hosts"))

        let digest = sha256Hex(secret)
        let list = root.appendingPathComponent("list.sha256")
        try Data("""
        \(digest)  ../\(outside.lastPathComponent)/secret.txt
        \(digest)  \(secretURL.path)
        \(sha256Hex(hosts))  /etc/hosts
        \(digest)  link.txt
        \(sha256Hex(inside))  inner-link.txt
        \(digest)  linkdir/secret.txt
        \(sha256Hex(inside))  sub/inside.txt
        \(digest)  ..
        \(digest)  .
        \(digest) \u{20}
        \(sha256Hex(inside))  inside.txt

        """.utf8).write(to: list)

        let results = try ChecksumListVerifier().verify(listAt: list)
        XCTAssertEqual(results.map(\.status), [
            .rejected(.outsideFolder), .rejected(.outsideFolder), .rejected(.outsideFolder),
            .rejected(.symbolicLink), .rejected(.symbolicLink), .rejected(.subfolder), .rejected(.subfolder),
            .rejected(.outsideFolder), .rejected(.outsideFolder), .rejected(.emptyName), .ok
        ])
        XCTAssertEqual(try Data(contentsOf: secretURL), secret)
    }

    func testChecksumVerifyRejectsFIFOWithoutBlocking() throws {
        let root = try temporaryDirectory()
        let fifo = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        defer { unlink(fifo.path) }
        let list = root.appendingPathComponent("list.sha256")
        try Data("\(sha256Hex(Data()))  pipe\n".utf8).write(to: list)

        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            box.set(Result { try ChecksumListVerifier().verify(listAt: list) })
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success else {
            // Release a blocked reader so the thread ends, then fail.
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            _ = done.wait(timeout: .now() + 5)
            return XCTFail("Verification blocked on a FIFO")
        }
        XCTAssertEqual(try box.get().get().map(\.status), [.rejected(.notRegularFile)])
    }

    func testChecksumVerifyReportsVeryLongLine() throws {
        let root = try temporaryDirectory()
        let data = Data("x".utf8)
        try data.write(to: root.appendingPathComponent("x.txt"))
        let list = root.appendingPathComponent("list.sha256")
        let long = sha256Hex(data) + "  " + String(repeating: "y", count: 100_000)
        try Data("\(long)\n\(sha256Hex(data))  x.txt\n".utf8).write(to: list)

        let results = try ChecksumListVerifier().verify(listAt: list)
        XCTAssertEqual(results.map(\.status), [.malformed(.tooLong), .ok])
        XCTAssertLessThanOrEqual(results[0].name.count, ChecksumListLimits.displayedLineLength)
    }

    func testChecksumVerifyRefusesBinaryEmptyAndOversizedLists() throws {
        let root = try temporaryDirectory()
        let cases: [(String, Data, ChecksumListError)] = [
            ("binary.sha256", Data([0x61, 0x00, 0x62, 0x0A]), .binary("binary.sha256")),
            ("latin.sha256", Data([0xFF, 0xFE, 0x61, 0x0A]), .notUTF8("latin.sha256")),
            ("empty.sha256", Data(), .empty("empty.sha256")),
            ("blank.sha256", Data(" \n\n\t\n".utf8), .empty("blank.sha256")),
            ("large.sha256", Data(repeating: 0x0A, count: ChecksumListLimits.maximumListSize + 1), .tooLarge("large.sha256")),
            ("lines.sha256", Data("A".utf8) + Data(repeating: 0x0A, count: ChecksumListLimits.maximumLineCount + 1),
             .tooManyLines("lines.sha256"))
        ]
        for (name, data, expected) in cases {
            let list = root.appendingPathComponent(name)
            try data.write(to: list)
            XCTAssertThrowsError(try ChecksumListVerifier().verify(listAt: list), name) { error in
                XCTAssertEqual(error as? ChecksumListError, expected, name)
            }
        }
        let other = root.appendingPathComponent("list.txt")
        try Data("x\n".utf8).write(to: other)
        XCTAssertThrowsError(try ChecksumListVerifier().verify(listAt: other)) { error in
            XCTAssertEqual(error as? ChecksumListError, .unsupportedList("list.txt"))
        }
        let linkedList = root.appendingPathComponent("linked.sha256")
        try FileManager.default.createSymbolicLink(at: linkedList, withDestinationURL: other)
        XCTAssertThrowsError(try ChecksumListVerifier().verify(listAt: linkedList)) { error in
            XCTAssertEqual(error as? ChecksumListError, .notRegularFile("linked.sha256"))
        }
    }

    /// A slash followed by a combining mark is one character to Swift but still a separator to
    /// `openat`; such names must be refused, not followed out of the folder (#207 tester round 1).
    func testChecksumVerifyRefusesSlashFollowedByCombiningMark() throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let secret = Data("outside\n".utf8)
        let mark = "\u{301}x"
        try secret.write(to: root.appendingPathComponent(mark))
        try secret.write(to: outside.appendingPathComponent(mark))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linkdir"), withDestinationURL: outside)
        let digest = sha256Hex(secret)
        let list = folder.appendingPathComponent("list.sha256")
        try Data("\(digest)  ../\(mark)\n\(digest)  linkdir/\(mark)\n\(digest)  /\(mark)\n".utf8).write(to: list)

        let results = try ChecksumListVerifier().verify(listAt: list)
        XCTAssertEqual(results.map(\.status), [.rejected(.outsideFolder), .rejected(.subfolder), .rejected(.outsideFolder)])
        XCTAssertThrowsError(try FileChecksumService().checksum(inFolder: -1, name: "linkdir/\(mark)", algorithm: .sha256,
                                                               reportedAs: list)) { error in
            XCTAssertEqual(error as? ChecksumEntryFailure, .notRegularFile)
        }
    }

    /// The temporary file name stays short, so a long destination name can still be saved.
    func testChecksumSaveAcceptsLongDestinationName() throws {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent(String(repeating: "n", count: 240) + ".sha256")
        try ChecksumListWriter().write(Data("x\n".utf8), to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), Data("x\n".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }

    /// A panel opened through a link to a folder verifies the list in the link's target;
    /// entries stay confined to that folder.
    func testChecksumVerifyWorksInAFolderOpenedThroughALink() throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let data = Data("x".utf8)
        try data.write(to: target.appendingPathComponent("x.txt"))
        try data.write(to: root.appendingPathComponent("sibling.txt"))
        try Data("\(sha256Hex(data))  x.txt\n\(sha256Hex(data))  ../sibling.txt\n".utf8)
            .write(to: target.appendingPathComponent("list.sha256"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let results = try ChecksumListVerifier().verify(listAt: link.appendingPathComponent("list.sha256"))
        XCTAssertEqual(results.map(\.status), [.ok, .rejected(.outsideFolder)])
    }

    func testChecksumVerifyCancellation() async throws {
        let root = try temporaryDirectory()
        let data = Data(repeating: 42, count: FileChecksumService.maximumReadSize * 4)
        try data.write(to: root.appendingPathComponent("big.bin"))
        let list = root.appendingPathComponent("list.sha256")
        try Data("\(sha256Hex(data))  big.bin\n".utf8).write(to: list)
        let gate = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let task = Task.detached {
            try ChecksumListVerifier(service: FileChecksumService(didReadChunk: { gate.signal(); resume.wait() }))
                .verify(listAt: list)
        }
        XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
        task.cancel()
        resume.signal()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func runShasum(_ arguments: [String], in folder: URL) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<[ChecksumLineResult], Error>?

    func set(_ result: Result<[ChecksumLineResult], Error>) {
        lock.withLock { value = result }
    }

    func get() throws -> Result<[ChecksumLineResult], Error> {
        try XCTUnwrap(lock.withLock { value })
    }
}
