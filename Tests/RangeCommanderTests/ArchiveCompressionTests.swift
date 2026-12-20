import CryptoKit
import Darwin
import Foundation
import LibArchiveBridge
import XCTest
@testable import RangeCommander

/// #222: compression levels, and creating TAR.XZ and 7z with the bundled libarchive.
final class ArchiveCompressionTests: XCTestCase {

    // MARK: - Normal keeps today's output

    /// SHA-256 of the archives the app wrote before #222 for `makeGoldenFixture` (computed on
    /// `868edb8`). For TAR.GZ the gzip MTIME field (bytes 4..<8, the time of writing) is zeroed.
    private static let goldenZIP = "a2864c45953e0f41a08cacee7bd2c2464226a544bea79c2c9a2a7ddec89718fb"
    private static let goldenTARGZ = "872ebdb94a6a53a4523817c5082dde5554ba591b785bb8dc9637025eaa122195"

    func testNormalLevelKeepsTodaysZIPAndTARGZBytes() async throws {
        let root = try temporaryDirectory()
        let sources = try makeGoldenFixture(in: root)
        for (format, golden) in [(ArchiveFormat.zip, Self.goldenZIP), (.tarGz, Self.goldenTARGZ)] {
            let explicit = root.appendingPathComponent("normal.\(format.fileExtension)")
            _ = try await SystemArchiveService().createArchive(sources, format: format, level: .normal, destination: explicit, progress: nil)
            XCTAssertEqual(try maskedHash(explicit, format), golden, "\(format) at Normal")

            let implicit = root.appendingPathComponent("default.\(format.fileExtension)")
            _ = try await SystemArchiveService().createArchive(sources, format: format, destination: implicit)
            XCTAssertEqual(try maskedHash(implicit, format), golden, "\(format) without a level")
        }
    }

    // MARK: - Formats and levels

    func testFormatsAndLevelsOffered() {
        XCTAssertEqual(ArchiveFormat.allCases, [.zip, .tar, .tarGz, .tarXz, .sevenZip])
        XCTAssertEqual(ArchiveFormat.tarXz.fileExtension, "tar.xz")
        XCTAssertEqual(ArchiveFormat.sevenZip.fileExtension, "7z")
        XCTAssertEqual(ArchiveCompressionLevel.levels(for: .zip), [.store, .fast, .normal, .best])
        XCTAssertEqual(ArchiveCompressionLevel.levels(for: .sevenZip), [.store, .fast, .normal, .best])
        XCTAssertEqual(ArchiveCompressionLevel.levels(for: .tarGz), [.fast, .normal, .best])
        XCTAssertEqual(ArchiveCompressionLevel.levels(for: .tarXz), [.fast, .normal, .best])
        XCTAssertEqual(ArchiveCompressionLevel.levels(for: .tar), [])

        let single = [URL(fileURLWithPath: "/tmp/Zpráva.pdf")]
        XCTAssertEqual(ArchiveCreationNaming.defaultName(for: single, format: .tarXz), "Zpráva.pdf.tar.xz")
        XCTAssertEqual(ArchiveCreationNaming.defaultName(for: single, format: .sevenZip), "Zpráva.pdf.7z")
        let chosen = URL(fileURLWithPath: "/tmp/Zpráva.pdf.tar.xz")
        XCTAssertEqual(ArchiveCreationNaming.destinationURL(chosen, matching: .sevenZip).lastPathComponent, "Zpráva.pdf.7z")
        XCTAssertEqual(ArchiveCreationNaming.destinationURL(URL(fileURLWithPath: "/tmp/a.7z"), matching: .tarXz).lastPathComponent,
                       "a.tar.xz")
    }

    func testLevelsChangeTheOutput() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("text.txt")
        let words = [
            "Range", "Commander", "archiv", "komprese", "soubor", "slo\u{17E}ka", "odkaz", "\u{FA}rove\u{148}",
            "p\u{159}ehled", "kop\u{ED}rov\u{E1}n\u{ED}", "p\u{159}esun", "rozbalen\u{ED}", "kontrola", "pam\u{11B}\u{165}", "rychlost",
            "metadata", "\u{10D}as", "opr\u{E1}vn\u{11B}n\u{ED}", "cesta", "panel", "okno", "nab\u{ED}dka", "dialog",
            "form\u{E1}t", "ulo\u{17E}it", "zru\u{161}it", "chyba", "\u{FA}sp\u{11B}ch", "seznam", "n\u{E1}hled", "filtr", "\u{159}azen\u{ED}"
        ]
        var generator = SplitMix64(seed: 222)
        var text = String()
        text.reserveCapacity(1_000_000)
        for index in 0..<25_000 {
            let value = generator.next()
            let w1 = words[Int((value >> 0) & 31)]
            let w2 = words[Int((value >> 8) & 31)]
            let w3 = words[Int((value >> 16) & 31)]
            let w4 = words[Int((value >> 24) & 31)]
            text += "\(w1) \(w2) \(w3) \(w4) #\(index % 29)\n"
        }
        try Data(text.utf8).write(to: source)
        let raw = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as! UInt64

        for format in [ArchiveFormat.zip, .tarGz, .tarXz, .sevenZip] {
            var sizes: [ArchiveCompressionLevel: UInt64] = [:]
            for level in ArchiveCompressionLevel.levels(for: format) {
                let archive = root.appendingPathComponent("\(level.rawValue).\(format.fileExtension)")
                _ = try await SystemArchiveService().createArchive([source], format: format, level: level, destination: archive, progress: nil)
                sizes[level] = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? UInt64
            }
            let fast = try XCTUnwrap(sizes[.fast]), normal = try XCTUnwrap(sizes[.normal]), best = try XCTUnwrap(sizes[.best])
            XCTAssertLessThan(fast, raw, "\(format)")
            XCTAssertGreaterThanOrEqual(fast, normal, "\(format)")
            XCTAssertGreaterThanOrEqual(normal, best, "\(format)")
            XCTAssertNotEqual(fast, best, "\(format): levels make no difference")
            if let store = sizes[.store] {
                XCTAssertGreaterThanOrEqual(store, raw, "\(format): Store compressed the data")
            }
        }
    }

    // MARK: - New formats keep the creation guarantees

    func testNewFormatsRoundTripInTheAppAndInSystemTar() async throws {
        for format in [ArchiveFormat.tarXz, .sevenZip] {
            for level in ArchiveCompressionLevel.levels(for: format) {
                let root = try temporaryDirectory()
                let fixture = try makeRoundTripFixture(in: root)
                let archive = root.appendingPathComponent("round.\(format.fileExtension)")
                _ = try await SystemArchiveService().createArchive(fixture.sources, format: format, level: level,
                                                                   destination: archive, progress: nil)
                let label = "\(format) \(level)"

                // The app browses it.
                let index = try ArchiveIndex.open(archive)
                let top = try index.items(in: "")
                XCTAssertEqual(Set(top.map { nfc($0.name) }), Set([fixture.folderName, fixture.bigName].map(nfc)), label)
                let inside = try index.items(in: try XCTUnwrap(top.first { nfc($0.name) == nfc(fixture.folderName) }).path)
                XCTAssertEqual(inside.first { nfc($0.name) == nfc(fixture.linkName) }?.kind, .link, label)
                XCTAssertEqual(inside.first { nfc($0.name) == nfc(fixture.emptyName) }?.kind, .directory, label)

                // The app extracts it with identical content.
                let output = root.appendingPathComponent("out", isDirectory: true)
                _ = try await SystemArchiveService().extractArchive(archive, to: output)
                let big = try XCTUnwrap(try child(of: output, named: fixture.bigName), label)
                XCTAssertEqual(try sha256(big), fixture.bigHash, label)
                let folder = try XCTUnwrap(try child(of: output, named: fixture.folderName), label)
                let note = try XCTUnwrap(try child(of: folder, named: fixture.noteName), label)
                XCTAssertEqual(try Data(contentsOf: note), fixture.noteData, label)
                let link = try XCTUnwrap(try child(of: folder, named: fixture.linkName), label)
                XCTAssertEqual(nfc(try FileManager.default.destinationOfSymbolicLink(atPath: link.path)), nfc(fixture.linkTarget), label)
                let empty = try XCTUnwrap(try child(of: folder, named: fixture.emptyName), label)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty.path), [], label)

                // /usr/bin/tar lists every entry.
                let listing = try runSystemTar(["-tvf", archive.path])
                XCTAssertEqual(listing.status, 0, "\(label): \(listing.error)")
                for name in [fixture.bigName, fixture.folderName, fixture.noteName, fixture.linkName, fixture.emptyName] {
                    XCTAssertTrue(nfc(listing.output).contains(nfc(name)), "\(label): /usr/bin/tar does not list \(name)")
                }
                XCTAssertTrue(nfc(listing.output).contains("-> " + nfc(fixture.linkTarget)), "\(label): link target")
            }
        }
    }

    func testNewFormatsNeverOverwriteAnExistingFile() async throws {
        for format in [ArchiveFormat.tarXz, .sevenZip] {
            let root = try temporaryDirectory()
            let source = root.appendingPathComponent("note.txt")
            try Data("hello".utf8).write(to: source)
            let archive = root.appendingPathComponent("note.\(format.fileExtension)")
            try Data("keep".utf8).write(to: archive)
            do {
                _ = try await SystemArchiveService().createArchive([source], format: format, level: .best, destination: archive, progress: nil)
                XCTFail("\(format): expected a destination collision")
            } catch let error as ArchiveServiceError {
                XCTAssertEqual(error, .destinationCollision(archive.lastPathComponent), "\(format)")
            }
            XCTAssertEqual(try Data(contentsOf: archive), Data("keep".utf8), "\(format)")
            XCTAssertTrue(try archiveArtifacts(in: root).isEmpty, "\(format)")
        }
    }

    func testCancellingWhileWritingANewFormatRemovesThePartialArchive() async throws {
        for format in [ArchiveFormat.tarXz, .sevenZip] {
            let root = try temporaryDirectory()
            let folder = root.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for index in 0..<4 { try Data(repeating: UInt8(index), count: 2_000_000).write(to: folder.appendingPathComponent("f\(index).bin")) }
            let archive = root.appendingPathComponent("folder.\(format.fileExtension)")
            let temporaryBefore = try temporaryItems()

            // Cancel after the writer has already written entries.
            let cancellation = CancellationGate()
            let service = SystemArchiveService(readDirectory: { directory in
                cancellation.readCount += 1
                if cancellation.readCount == 3 { cancellation.cancel?() }
                return readdir(directory)
            })
            let task = Task { try await service.createArchive([folder], format: format, level: .normal, destination: archive, progress: nil) }
            cancellation.cancel = { task.cancel() }
            do {
                _ = try await task.value
                XCTFail("\(format): expected cancellation")
            } catch let error as ArchiveServiceError {
                XCTAssertEqual(error, .cancelled, "\(format)")
            }
            XCTAssertGreaterThanOrEqual(cancellation.readCount, 3, "\(format): cancelled before writing")
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path), "\(format)")
            XCTAssertTrue(try archiveArtifacts(in: root).isEmpty, "\(format)")
            XCTAssertEqual(try temporaryItems().subtracting(temporaryBefore).filter { !$0.hasPrefix("RangeCommanderCompression-") }, [],
                           "\(format): the writer left something in $TMPDIR")
        }
    }

    // MARK: - The last choice is remembered

    func testTheLastFormatAndLevelAreRememberedInIsolatedDefaults() throws {
        let defaults = try isolatedTestDefaults().defaults

        let fresh = ArchiveCreationPreferences(defaults: defaults)
        XCTAssertEqual(fresh.format, .zip)
        XCTAssertEqual(fresh.level(for: .zip), .normal)

        fresh.save(format: .sevenZip, level: .best)
        let reopened = ArchiveCreationPreferences(defaults: defaults)
        XCTAssertEqual(reopened.format, .sevenZip)
        XCTAssertEqual(reopened.level(for: .sevenZip), .best)
        XCTAssertEqual(reopened.level(for: .tarXz), .best)
        // A remembered level a format does not offer falls back to Normal.
        reopened.save(format: .zip, level: .store)
        XCTAssertEqual(ArchiveCreationPreferences(defaults: defaults).level(for: .tarGz), .normal)

        defaults.set("rar", forKey: ArchiveCreationPreferences.formatKey)
        defaults.set("ultra", forKey: ArchiveCreationPreferences.levelKey)
        let invalid = ArchiveCreationPreferences(defaults: defaults)
        XCTAssertEqual(invalid.format, .zip)
        XCTAssertEqual(invalid.level(for: .zip), .normal)
    }

    // MARK: - Unsupported levels refused

    func testUnsupportedLevelsAreRefusedWithoutWriting() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: source)

        let unsupported: [(ArchiveFormat, ArchiveCompressionLevel)] = [
            (.tar, .store), (.tar, .fast), (.tar, .best),
            (.tarGz, .store),
            (.tarXz, .store)
        ]
        for (format, level) in unsupported {
            let archive = root.appendingPathComponent("refused-\(format.rawValue)-\(level.rawValue).\(format.fileExtension)")
            do {
                _ = try await SystemArchiveService().createArchive([source], format: format, level: level, destination: archive, progress: nil)
                XCTFail("\(format) at \(level) must be refused")
            } catch {
                // Expected.
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path), "\(format) \(level): archive was created")
            XCTAssertTrue(try archiveArtifacts(in: root).isEmpty, "\(format) \(level): temporary artifact left behind")
        }

        // C bridge also rejects invalid (format, level) combinations directly.
        let sink = root.appendingPathComponent("sink.bin")
        let fd = open(sink.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertNil(rc_archive_writer_open_fd_with_level(fd, Int32(RC_ARCHIVE_WRITER_FORMAT_TAR), Int32(RC_ARCHIVE_WRITER_LEVEL_FAST)))
        XCTAssertNil(rc_archive_writer_open_fd_with_level(fd, Int32(RC_ARCHIVE_WRITER_FORMAT_TAR_GZ), Int32(RC_ARCHIVE_WRITER_LEVEL_STORE)))
        XCTAssertNil(rc_archive_writer_open_fd_with_level(fd, Int32(RC_ARCHIVE_WRITER_FORMAT_TAR_XZ), Int32(RC_ARCHIVE_WRITER_LEVEL_STORE)))
        XCTAssertNil(rc_archive_writer_open_fd_with_level(fd, 99, Int32(RC_ARCHIVE_WRITER_LEVEL_NORMAL)))
        XCTAssertNil(rc_archive_writer_open_fd_with_level(fd, Int32(RC_ARCHIVE_WRITER_FORMAT_ZIP), 99))
    }

    // MARK: - 7z metadata behaviour

    /// Records what a 7z created and extracted by the app keeps and loses:
    /// - POSIX permissions (0600, 0755 files; 0700, 0750 folders) are preserved via libarchive's
    ///   7z WinAttributes UNIX mode bits (and extractor enforces >= 0600 on files, >= 0700 on dirs).
    /// - Symbolic links are stored as links and extracted with their exact target, but symlink mtime
    ///   is not restored by extraction.
    /// - Empty folders are preserved.
    /// - Modification times of files and folders are preserved to 100 ns (Windows FILETIME); sub-100 ns
    ///   nanoseconds are truncated.
    func testSevenZipStoresWhatItCan() async throws {
        let root = try temporaryDirectory()
        let src = root.appendingPathComponent("src", isDirectory: true)
        let folder = src.appendingPathComponent("folder", isDirectory: true)
        let empty = folder.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        let secret = folder.appendingPathComponent("secret.txt")
        let tool = folder.appendingPathComponent("tool.sh")
        let linkPath = folder.path + "/link"
        try Data("secret".utf8).write(to: secret)
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        XCTAssertEqual(symlink("secret.txt", linkPath), 0)

        XCTAssertEqual(chmod(secret.path, 0o600), 0)
        XCTAssertEqual(chmod(tool.path, 0o755), 0)
        XCTAssertEqual(chmod(empty.path, 0o750), 0)
        XCTAssertEqual(chmod(folder.path, 0o700), 0)

        func setTimespec(_ path: String, sec: Int, nsec: Int) {
            var times = [timespec(tv_sec: sec, tv_nsec: nsec), timespec(tv_sec: sec, tv_nsec: nsec)]
            XCTAssertEqual(utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW), 0, path)
        }
        // Use sub-100 ns values to observe 7z's 100 ns FILETIME truncation.
        setTimespec(secret.path, sec: 1_700_000_100, nsec: 123_456_789)
        setTimespec(tool.path, sec: 1_700_000_200, nsec: 234_567_891)
        setTimespec(linkPath, sec: 1_700_000_300, nsec: 345_678_900)
        setTimespec(empty.path, sec: 1_700_000_400, nsec: 456_789_000)
        setTimespec(folder.path, sec: 1_700_000_500, nsec: 567_890_000)

        let archive = root.appendingPathComponent("meta.7z")
        _ = try await SystemArchiveService().createArchive([folder], format: .sevenZip, level: .normal, destination: archive, progress: nil)

        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: output)

        func statOf(_ path: String) throws -> stat {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return info
        }

        let outFolder = output.appendingPathComponent("folder", isDirectory: true)
        let secretInfo = try statOf(outFolder.appendingPathComponent("secret.txt").path)
        let toolInfo = try statOf(outFolder.appendingPathComponent("tool.sh").path)
        let linkInfo = try statOf(outFolder.appendingPathComponent("link").path)
        let emptyInfo = try statOf(outFolder.appendingPathComponent("empty").path)
        let folderInfo = try statOf(outFolder.path)

        // Permissions preserved for files and folders.
        XCTAssertEqual(secretInfo.st_mode & 0o777, 0o600)
        XCTAssertEqual(toolInfo.st_mode & 0o777, 0o755)
        XCTAssertEqual(emptyInfo.st_mode & 0o777, 0o750)
        XCTAssertEqual(folderInfo.st_mode & 0o777, 0o700)

        // Symlink preserved as symlink with exact target; extraction leaves link mtime at current time.
        XCTAssertEqual(linkInfo.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: outFolder.appendingPathComponent("link").path), "secret.txt")
        XCTAssertNotEqual(linkInfo.st_mtimespec.tv_sec, 1_700_000_300)

        // Empty folder preserved.
        XCTAssertEqual(emptyInfo.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outFolder.appendingPathComponent("empty").path), [])

        // Modification times preserved to 100 ns precision (7z FILETIME truncates <100 ns digits).
        XCTAssertEqual(secretInfo.st_mtimespec.tv_sec, 1_700_000_100)
        XCTAssertEqual(secretInfo.st_mtimespec.tv_nsec, 123_456_700)
        XCTAssertEqual(toolInfo.st_mtimespec.tv_sec, 1_700_000_200)
        XCTAssertEqual(toolInfo.st_mtimespec.tv_nsec, 234_567_800)
        XCTAssertEqual(emptyInfo.st_mtimespec.tv_sec, 1_700_000_400)
        XCTAssertEqual(emptyInfo.st_mtimespec.tv_nsec, 456_789_000)
        XCTAssertEqual(folderInfo.st_mtimespec.tv_sec, 1_700_000_500)
        XCTAssertEqual(folderInfo.st_mtimespec.tv_nsec, 567_890_000)
    }

    // MARK: - Opt-in peak memory check (64 MiB input)

    /// Opt-in check (run with `RC_RUN_COMPRESSION_MEMORY_TEST=1`) verifying that TAR.XZ and 7z at
    /// Best stay bounded in peak RSS and open/verify cleanly under the 256 MiB decoder cap.
    func testBestPresetPeakMemoryIsBoundedOptIn() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RC_RUN_COMPRESSION_MEMORY_TEST"] == "1",
                          "Set RC_RUN_COMPRESSION_MEMORY_TEST=1 to run the 64 MiB peak memory check")
        let root = try temporaryDirectory()
        let payload = root.appendingPathComponent("payload.bin")
        var generator = SplitMix64(seed: 222)
        var data = Data(capacity: 64 * 1024 * 1024)
        for _ in 0..<(32 * 1024 * 1024 / 8) {
            withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) }
        }
        let line = Data("Range Commander archive compression benchmark #222 line.\n".utf8)
        while data.count < 64 * 1024 * 1024 {
            data.append(line.prefix(min(line.count, 64 * 1024 * 1024 - data.count)))
        }
        try data.write(to: payload)

        func maxRSSBytes() -> UInt64 {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return UInt64(usage.ru_maxrss)
        }

        let service = SystemArchiveService()
        for format in [ArchiveFormat.tarXz, .sevenZip] {
            let normalArchive = root.appendingPathComponent("normal.\(format.fileExtension)")
            _ = try await service.createArchive([payload], format: format, level: .normal, destination: normalArchive, progress: nil)
            let afterNormal = maxRSSBytes()

            let bestArchive = root.appendingPathComponent("best.\(format.fileExtension)")
            _ = try await service.createArchive([payload], format: format, level: .best, destination: bestArchive, progress: nil)
            let afterBest = maxRSSBytes()

            let deltaMiB = Double(afterBest >= afterNormal ? afterBest - afterNormal : 0) / (1024 * 1024)
            XCTAssertLessThan(deltaMiB, 256.0, "\(format): Best exceeded +256 MiB above Normal (\(deltaMiB) MiB)")

            // Best archive must open and pass verification under the app's 256 MiB decoder cap.
            let verified = try await service.testArchive(bestArchive)
            XCTAssertEqual(verified.itemCount, 1, "\(format)")
            XCTAssertEqual(verified.bytes, UInt64(data.count), "\(format)")
        }
    }

    // MARK: - Fixtures

    private func makeGoldenFixture(in root: URL) throws -> [URL] {
        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("folder/empty"), withIntermediateDirectories: true)
        let text = src.appendingPathComponent("P\u{159}\u{ED}li\u{161} \u{17E}lu\u{165}ou\u{10D}k\u{FD} k\u{16F}\u{148}.txt")
        try Data(String(repeating: "golden line\n", count: 200).utf8).write(to: text)
        let bin = src.appendingPathComponent("folder/data.bin")
        try Data((0..<65_536).map { UInt8(($0 * 31) % 251) }).write(to: bin)
        XCTAssertEqual(symlink("../" + text.lastPathComponent, src.path + "/folder/odkaz"), 0)
        chmod(text.path, 0o644); chmod(bin.path, 0o600)
        lchmod(src.path + "/folder/odkaz", 0o755)
        chmod(src.path + "/folder/empty", 0o755); chmod(src.path + "/folder", 0o755)
        func setTime(_ path: String, _ seconds: Int) {
            var times = [timeval(tv_sec: seconds, tv_usec: 0), timeval(tv_sec: seconds, tv_usec: 0)]
            XCTAssertEqual(lutimes(path, &times), 0, path)
        }
        setTime(text.path, 1_700_000_000); setTime(bin.path, 1_700_000_100)
        setTime(src.path + "/folder/odkaz", 1_700_000_200)
        setTime(src.path + "/folder/empty", 1_700_000_300); setTime(src.path + "/folder", 1_700_000_400)
        return [text, src.appendingPathComponent("folder")]
    }

    private struct RoundTripFixture {
        let sources: [URL]
        let folderName = "Složka \u{10D}e\u{161}tina"
        let bigName = "velk\u{FD} soubor.bin"
        let noteName = "\u{17E}lu\u{165}ou\u{10D}k\u{FD} k\u{16F}\u{148}.txt"
        let linkName = "odkaz na pozn\u{E1}mku"
        let linkTarget = "\u{17E}lu\u{165}ou\u{10D}k\u{FD} k\u{16F}\u{148}.txt"
        let emptyName = "pr\u{E1}zdn\u{E1}"
        let noteData = Data("Příliš žluťoučký kůň úpěl ďábelské ódy.\n".utf8)
        var bigHash = ""
    }

    private func makeRoundTripFixture(in root: URL) throws -> RoundTripFixture {
        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: false)
        var fixture = RoundTripFixture(sources: [])
        let folder = src.appendingPathComponent(fixture.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(fixture.emptyName), withIntermediateDirectories: true)
        try fixture.noteData.write(to: folder.appendingPathComponent(fixture.noteName))
        XCTAssertEqual(symlink(fixture.linkTarget, folder.path + "/" + fixture.linkName), 0)
        // About 6 MB: half pseudo-random, half compressible.
        var generator = SplitMix64(seed: 222)
        var big = Data(capacity: 6_000_000)
        for _ in 0..<375_000 { withUnsafeBytes(of: generator.next()) { big.append(contentsOf: $0) } }
        big.append(Data(String(repeating: "komprese #222 ", count: 214_286).utf8))
        let bigURL = src.appendingPathComponent(fixture.bigName)
        try big.write(to: bigURL)
        fixture.bigHash = try sha256(bigURL)
        return RoundTripFixture(sources: [folder, bigURL], bigHash: fixture.bigHash)
    }

    // MARK: - Helpers

    private func maskedHash(_ archive: URL, _ format: ArchiveFormat) throws -> String {
        var data = try Data(contentsOf: archive)
        if format == .tarGz { data.replaceSubrange(4..<8, with: [0, 0, 0, 0]) }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func nfc(_ string: String) -> String { string.precomposedStringWithCanonicalMapping }

    /// The child whose name matches in any Unicode normalization form.
    private func child(of folder: URL, named name: String) throws -> URL? {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .first { nfc($0) == nfc(name) }
            .map { folder.appendingPathComponent($0) }
    }

    private func runSystemTar(_ arguments: [String]) throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: outputData, as: UTF8.self), String(decoding: errorData, as: UTF8.self))
    }

    private func archiveArtifacts(in root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".range-commander-archive-") }
    }

    private func temporaryItems() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderCompression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class CancellationGate: @unchecked Sendable {
    var readCount = 0
    var cancel: (() -> Void)?
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
