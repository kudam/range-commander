import Foundation
import XCTest
@testable import RangeCommander

final class LibArchiveIntegrationTests: XCTestCase {
    func testVendoredLibArchiveReadsTarAndTarGzipFixturesThroughNoFollowIndex() throws {
        for name in ["tiny.tar", "tiny.tar.gz"] {
            #if SWIFT_PACKAGE
            let source = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil))
            #else
            let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
            #endif
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let copy = directory.appendingPathComponent(name)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.copyItem(at: source, to: copy)
            let index = try ArchiveIndex.open(copy)
            XCTAssertEqual(try index.items(in: "").count, 2, name)
        }
    }

    @MainActor
    func testLZMAAndLZMA2AndBzip2AndTarXZBrowsePreviewAndExtractMatchingBytes() async throws {
        for compression in ["lzma1", "lzma2", "bzip2", "xz"] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let archive = try makeArchive(in: root, compression: compression)
            let index = try ArchiveIndex.open(archive)
            let folder = try XCTUnwrap(index.items(in: "").first { $0.name == "folder" })
            let member = try XCTUnwrap(index.items(in: folder.path).first { $0.name == "readme.txt" })
            let expected = try Data(contentsOf: root.appendingPathComponent("source/folder/readme.txt"))
            guard case .archive(let listing) = try await ContentViewerLoader().load(FileEntry(url: archive)) else {
                return XCTFail("F3 must agree with panel browsing: \(compression)")
            }
            XCTAssertTrue(listing.entries.contains("folder/readme.txt"))
            guard case .text(let text) = try await ArchiveContentViewerLoader(
                archiveURL: archive, memberPath: "folder/readme.txt"
            ).load(FileEntry(url: archive)) else { return XCTFail("Expected native member preview") }
            XCTAssertEqual(Data(text.value.utf8), expected)

            let selected = root.appendingPathComponent("selected")
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            try await ArchiveSelectionTestSupport.extract([member], of: index, to: selected)
            XCTAssertEqual(try Data(contentsOf: selected.appendingPathComponent("folder/readme.txt")), expected)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.path), ["folder"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: selected.appendingPathComponent("folder").path), ["readme.txt"])

            let whole = root.appendingPathComponent("whole")
            _ = try await SystemArchiveService().extractArchive(archive, to: whole)
            let independent = root.appendingPathComponent("independent")
            try FileManager.default.createDirectory(at: independent, withIntermediateDirectories: false)
            try runTar(["-xf", archive.path, "-C", independent.path])
            for path in ["alpha.txt", "folder/readme.txt"] {
                let original = try Data(contentsOf: root.appendingPathComponent("source/" + path))
                XCTAssertEqual(try Data(contentsOf: whole.appendingPathComponent(path)), original, compression)
                XCTAssertEqual(try Data(contentsOf: independent.appendingPathComponent(path)), original, compression)
            }
        }
    }

    /// Upstream libarchive falls back to running `bzip2`, `zstd`, `lz4` etc.
    /// found through PATH when a codec is not built in. Fake programs that
    /// leave a marker prove that no reader path starts a child process.
    @MainActor
    func testCompressedStreamsAreDecodedInProcessAndUnknownCodecsAreUnsupported() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data("bzip2 preview: příliš žluťoučký kůň.\n".utf8).write(to: source.appendingPathComponent("folder/readme.txt"))
        try Data("independent alpha bytes\n".utf8).write(to: source.appendingPathComponent("alpha.txt"))
        let bzip = root.appendingPathComponent("sample.tar.bz2")
        try runTar(["-cjf", bzip.path, "-C", source.path, "alpha.txt", "folder"])

        let fakeBin = root.appendingPathComponent("fake-bin")
        let markers = root.appendingPathComponent("markers")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: false)
        for program in ["bzip2", "zstd", "lz4", "lzop", "lrzip", "grzip", "xz", "lzma", "lzip", "gzip", "uudecode"] {
            let script = root.appendingPathComponent("fake-bin/" + program)
            // A shell redirection leaves the marker; draining stdin keeps the
            // parent free of SIGPIPE. Nothing is written outside `root`.
            try Data("#!/bin/sh\n: > '\(markers.path)/\(program)'\nexec /bin/cat > /dev/null\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        let savedPath = getenv("PATH").map { String(cString: $0) }
        setenv("PATH", fakeBin.path, 1)
        defer {
            if let savedPath { setenv("PATH", savedPath, 1) } else { unsetenv("PATH") }
        }

        do {
            let index = try ArchiveIndex.open(bzip)
            let folder = try XCTUnwrap(index.items(in: "").first { $0.name == "folder" })
            let member = try XCTUnwrap(index.items(in: folder.path).first { $0.name == "readme.txt" })
            let expected = try Data(contentsOf: source.appendingPathComponent("folder/readme.txt"))
            guard case .archive(let listing) = try await ContentViewerLoader().load(FileEntry(url: bzip)) else {
                return XCTFail("F3 must list the tar.bz2 like the panel")
            }
            XCTAssertTrue(listing.entries.contains("folder/readme.txt"))
            guard case .text(let text) = try await ArchiveContentViewerLoader(
                archiveURL: bzip, memberPath: "folder/readme.txt"
            ).load(FileEntry(url: bzip)) else { return XCTFail("Expected tar.bz2 member preview") }
            XCTAssertEqual(Data(text.value.utf8), expected)
            let selected = root.appendingPathComponent("selected")
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            try await ArchiveSelectionTestSupport.extract([member], of: index, to: selected)
            XCTAssertEqual(try Data(contentsOf: selected.appendingPathComponent("folder/readme.txt")), expected)
            let whole = root.appendingPathComponent("whole")
            _ = try await SystemArchiveService().extractArchive(bzip, to: whole)
            for path in ["alpha.txt", "folder/readme.txt"] {
                XCTAssertEqual(try Data(contentsOf: whole.appendingPathComponent(path)),
                               try Data(contentsOf: source.appendingPathComponent(path)), path)
            }
        } catch {
            XCTFail("tar.bz2 must be browsed, previewed and extracted in-process: \(error)")
        }

        let padding = Data(repeating: 0, count: 64)
        // A standalone `log.zst` is not an archive at all; F3 must still offer its raw bytes.
        let unsupported: [(String, [UInt8], String)] = [
            ("log.zst", [0x28, 0xB5, 0x2F, 0xFD, 0x24, 0x05, 0x29, 0x00], "Zstandard"),
            ("sample.tar.zst", [0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x00], "Zstandard"),
            ("frame.tar.lz4", [0x04, 0x22, 0x4D, 0x18, 0x64, 0x40, 0xA7], "LZ4"),
            ("legacy.tar.lz4", [0x02, 0x21, 0x4C, 0x18], "LZ4"),
            ("sample.tar.lzo", [0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A], "lzop"),
            ("sample.tar.lrz", Array("LRZI".utf8) + [0x00, 0x06], "lrzip"),
            ("sample.tar.grz", Array("GRZipII".utf8) + [0x00, 0x02, 0x04, 0x3A, 0x29], "grzip")
        ]
        for (name, magic, codec) in unsupported {
            let url = root.appendingPathComponent(name)
            let bytes = Data(magic) + padding
            try bytes.write(to: url)
            XCTAssertThrowsError(try ArchiveIndex.open(url)) {
                XCTAssertEqual($0 as? ArchiveBrowserError, .unsupportedCompression, "panel: \(name)")
            }
            do {
                guard case .binary(let binary) = try await ContentViewerLoader().load(FileEntry(url: url)) else {
                    return XCTFail("F3 must offer the raw bytes of \(name)")
                }
                let hexSource = try XCTUnwrap(binary.hexSource, "F3 must page Hex for \(name)")
                XCTAssertEqual(hexSource.byteCount, UInt64(bytes.count), name)
                XCTAssertEqual(try ContentViewerHexPageReader.read(from: hexSource, offset: 0).byteCount, bytes.count, name)
                XCTAssertTrue(binary.statusText.contains(codec), "F3 must name \(codec): \(binary.statusText)")
            } catch {
                XCTFail("F3 must not fail for unsupported compression in \(name): \(error)")
            }
            let target = root.appendingPathComponent("extract-" + name)
            do {
                _ = try await SystemArchiveService().extractArchive(url, to: target)
                XCTFail("Extraction must fail for \(name)")
            } catch {
                XCTAssertEqual(error as? ArchiveBrowserError, .unsupportedCompression, "extract: \(name) \(error)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), name)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: markers.path).sorted(), [],
                       "libarchive started external decompression programs")
    }

    func testUnsupportedCodecIsDistinguishedFromCorruptionInPanelAndF3() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let unsupported = root.appendingPathComponent("sample.tar.zst")
        try (Data([0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x00]) + Data(repeating: 0, count: 64)).write(to: unsupported)
        let corrupt = root.appendingPathComponent("corrupt.7z")
        try Data("broken archive".utf8).write(to: corrupt)
        for (url, expected) in [(unsupported, ArchiveBrowserError.unsupportedCompression),
                                (corrupt, ArchiveBrowserError.invalidArchive)] {
            XCTAssertThrowsError(try ArchiveIndex.open(url)) { error in
                XCTAssertEqual(error as? ArchiveBrowserError, expected)
            }
        }
        // F3 opens the unsupported stream as raw bytes, but a corrupt archive stays an error.
        guard case .binary(let binary) = try await ContentViewerLoader().load(FileEntry(url: unsupported)) else {
            return XCTFail("F3 must offer the raw bytes of an unsupported compressed stream")
        }
        XCTAssertNotNil(binary.hexSource)
        XCTAssertTrue(binary.statusText.contains("Zstandard"), binary.statusText)
        do {
            _ = try await ContentViewerLoader().load(FileEntry(url: corrupt))
            XCTFail("F3 must report the archive error instead of displaying binary data")
        } catch {
            XCTAssertEqual(error as? ArchiveBrowserError, .invalidArchive)
        }
        XCTAssertNotEqual(ArchiveBrowserError.unsupportedCompression.errorDescription,
                          ArchiveBrowserError.invalidArchive.errorDescription)
    }

    @MainActor
    func testLZMAAndBzip2ArchivesRetainEntryLimitsDiskChecksCancellationAndRollback() async throws {
        for compression in ["lzma1", "lzma2", "bzip2", "xz"] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let archive = try makeArchive(in: root, compression: compression,
                                          payload: Data(repeating: 0x61, count: 512 * 1024))
            XCTAssertThrowsError(try ArchiveIndex.open(archive, entryLimit: 1)) {
                XCTAssertEqual($0 as? ArchiveBrowserError, .tooManyEntries)
            }
            let token = try XCTUnwrap(ArchiveScanCancellation())
            token.cancel()
            XCTAssertThrowsError(try ArchiveIndex.open(archive, cancellation: token)) {
                XCTAssertEqual($0 as? ArchiveBrowserError, .cancelled)
            }
            let index = try ArchiveIndex.open(archive)
            let folder = try XCTUnwrap(index.items(in: "").first { $0.name == "folder" })
            let destination = root.appendingPathComponent("target")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let items = try index.items(in: folder.path)
            let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
            let history = OperationHistory()
            do {
                try await ArchiveSelectionTestSupport.extract(items, of: index, to: destination, history: history,
                                                              availableSpace: { _, url in ArchiveSelectionTestSupport.isStaging(url) ? 0 : .max })
                XCTFail("Expected insufficient space: \(compression)")
            } catch {
                XCTAssertEqual(error as? ArchiveBrowserError, .insufficientSpace, compression)
            }
            // Cancelled while the stream is decoded into staging: the first update comes before any byte.
            do {
                try await ArchiveSelectionTestSupport.extract(items, of: index, to: destination, history: history,
                                                              progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
                XCTFail("Expected cancellation during decompression: \(compression)")
            } catch {
                XCTAssertEqual(error as? ArchiveServiceError, .cancelled, compression)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], compression)
            XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore, compression)
            XCTAssertFalse(history.canUndo, compression)
        }
    }

    func testLZMADecoderRejectsOversizedDictionaryBeforeAllocatingIt() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Small XZ and macOS-tar LZMA 7z streams with their dictionary
        // properties changed to 1 GiB and header CRCs recomputed. The decoder
        // must reject the advertised budget before allocating that dictionary.
        let fixtures = [
            ("dictionary.tar.xz", "/Td6WFoAAATm1rRGAgAhASYAAADV185TAQAWZGVjb2RlciBidWRnZXQgZml4dHVyZQoAAKhuq3mO/XvRAAEvF4EISbEftvN9AQAAAAAEWVo="),
            ("dictionary.7z", "N3q8ryccAAOjW2drRAAAAAAAAAB8AAAAAAAAAJFaKAQAPYiIJ0xtGG+SOsPtBqxRB4IGNtn4xvhzeRMxPvONJqwc9NLdK1U4Dm3+FMeOZByWVjOtRiy7FHS1oPQ3/f//8RXAAAEEBgABCUQABwsBAAEjAwEBBV0AAABADD8ACAoBBX7lrQAABQERJwBiAGEAcwBlAGwAaQBuAGUALQBzAGkAegBlAC4AagBzAG8AbgAAABQKAQDubntSZXTdARIKAQDubntSZXTdARMKAQAo/HxSZXTdARUGAQAggKSBAAA=")
        ]
        for (name, base64) in fixtures {
            let archive = root.appendingPathComponent(name)
            try XCTUnwrap(Data(base64Encoded: base64)).write(to: archive)
            XCTAssertThrowsError(try ArchiveIndex.open(archive)) {
                XCTAssertEqual($0 as? ArchiveBrowserError, .decoderMemoryLimit, name)
            }
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommander-LZMA-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func runTar(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func makeArchive(in root: URL, compression: String,
                             payload: Data = Data("LZMA preview: příliš žluťoučký kůň.\n".utf8)) throws -> URL {
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try payload.write(to: source.appendingPathComponent("folder/readme.txt"))
        try Data("independent alpha bytes\n".utf8).write(to: source.appendingPathComponent("alpha.txt"))
        let archive = root.appendingPathComponent(compression == "xz" ? "sample.tar.xz" : "sample.7z")
        let options = compression == "xz" ? ["-cJf"] : ["--format", "7zip", "--options", "compression=" + compression, "-cf"]
        try runTar(options + [archive.path, "-C", source.path, "alpha.txt", "folder"])
        return archive
    }

    @MainActor
    func testVendoredLibArchiveReadsRAR4RAR5AndStored7ZipFixtures() async throws {
        let cases: [(name: String, expectedFormat: String, expectedPaths: Set<String>, payloadPath: String, expectedPrefix: Data)] = [
            ("libarchive-rar4.rar", "rar", ["test.txt", "testlink", "testdir/test.txt", "testdir", "testemptydir"], "test.txt", Data("test text document\r\n".utf8)),
            ("libarchive-rar5-stored.rar", "rar", ["make_uue.tcl", "cebula.txt", "test.bin"], "cebula.txt", Data("Cebula".utf8)),
            ("libarchive-7zip-copy.7z", "7", ["file1"], "file1", Data("    ".utf8))
        ]

        for fixture in cases {
            #if SWIFT_PACKAGE
            let source = try XCTUnwrap(Bundle.module.url(forResource: fixture.name, withExtension: nil))
            #else
            let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: fixture.name, withExtension: nil))
            #endif
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let archive = directory.appendingPathComponent(fixture.name)
            try FileManager.default.copyItem(at: source, to: archive)

            let index = try ArchiveIndex.open(archive)
            XCTAssertTrue(index.detectedFormat.lowercased().contains(fixture.expectedFormat), fixture.name)
            func items(in key: String, prefix: String = "") throws -> [(path: String, item: ArchiveItem)] {
                let visibleItems = try index.items(in: key)
                var result: [(String, ArchiveItem)] = []
                for item in visibleItems {
                    let path = prefix.isEmpty ? item.name : prefix + "/" + item.name
                    result.append((path, item))
                    if item.isDirectory { result.append(contentsOf: try items(in: item.path, prefix: path)) }
                }
                return result
            }
            let indexed = try items(in: "")
            let paths = indexed.map(\.path)
            XCTAssertEqual(Set(paths), fixture.expectedPaths, fixture.name)

            let selected = try XCTUnwrap(indexed.first(where: { $0.path == fixture.payloadPath }))
            let destination = directory.appendingPathComponent("output", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try await ArchiveSelectionTestSupport.extract([selected.item], of: index, to: destination)
            let extracted = try Data(contentsOf: destination.appendingPathComponent(selected.path))
            XCTAssertTrue(extracted.starts(with: fixture.expectedPrefix), fixture.name)
        }
    }
}
