import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

extension RangeCommanderTests {
    func testSearchFiltersByMinimumSize() throws {
        let directory = try temporaryDirectory()
        let small = directory.appendingPathComponent("small.txt")
        let large = directory.appendingPathComponent("large.txt")
        FileManager.default.createFile(atPath: small.path, contents: Data(repeating: 0, count: 2))
        FileManager.default.createFile(atPath: large.path, contents: Data(repeating: 0, count: 20))

        let request = SearchRequest(
            root: directory,
            query: ".txt",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 10,
            caseSensitive: false
        )
        let results = try SearchService().search(request)

        XCTAssertEqual(results.results.map(\.name), ["large.txt"])
    }

    func testContentSearchFindsRecursiveUTF8TextAndReturnsUsefulExcerpt() throws {
        let root = try temporaryDirectory()
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let file = nested.appendingPathComponent("notes.txt")
        try Data("A long line before the distinctive phrase and after it.".utf8).write(to: file)

        let outcome = try SearchService().search(SearchRequest(
            root: root,
            query: "DISTINCTIVE PHRASE",
            regex: false,
            includeFiles: true,
            includeDirectories: true,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true
        ))

        XCTAssertEqual(outcome.results.map(\.entry.url), [file])
        XCTAssertTrue(outcome.results[0].excerpt?.contains("distinctive phrase") == true)
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertFalse(outcome.reachedWorkLimit)
    }

    func testFilenameRegexSearchRemainsAvailable() throws {
        let root = try temporaryDirectory()
        let matching = root.appendingPathComponent("report-42.txt")
        let other = root.appendingPathComponent("report-final.txt")
        try Data().write(to: matching)
        try Data().write(to: other)

        let outcome = try SearchService().search(SearchRequest(
            root: root,
            query: "^report-[0-9]+\\.txt$",
            regex: true,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: true
        ))

        XCTAssertEqual(outcome.results.map(\.entry.url), [matching])
        XCTAssertNil(outcome.results.first?.excerpt)
    }

    func testContentSearchScansHiddenBinaryAndOversizedFilesAndReadsBOMUTF16() throws {
        let root = try temporaryDirectory()
        let visible = root.appendingPathComponent("visible.txt")
        try Data("match in visible file".utf8).write(to: visible)
        let hidden = root.appendingPathComponent(".hidden.txt")
        try Data("match in hidden file".utf8).write(to: hidden)
        let binary = root.appendingPathComponent("binary.dat")
        try Data([0x00, 0xFF, 0xFE, 0x41, 0x00]).write(to: binary)
        let oversized = root.appendingPathComponent("oversized.txt")
        try Data(repeating: 0x41, count: 1_048_577).write(to: oversized)
        let utf16 = root.appendingPathComponent("utf16.txt")
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append("match in UTF-16 file".data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16)

        let outside = try temporaryDirectory().appendingPathComponent("linked.txt")
        try Data("match through symlink".utf8).write(to: outside)
        let link = root.appendingPathComponent("linked.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)

        let outcome = try SearchService().search(SearchRequest(
            root: root,
            query: "match",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true,
            includeHidden: true
        ))

        XCTAssertEqual(Set(outcome.results.map(\.entry.url)), Set([visible, hidden, utf16]))
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertFalse(outcome.reachedWorkLimit)
    }

    func testContentSearchScansTorrentPomAndLargeBinaryAcrossChunkBoundary() throws {
        let root = try temporaryDirectory()
        let torrent = root.appendingPathComponent("sample.torrent")
        var torrentData = Data(repeating: 0, count: 65_533)
        torrentData.append(contentsOf: [0, 0xFF, 0xFE])
        torrentData.append(Data("NeedleTorrentMetadata".utf8))
        torrentData.append(contentsOf: [0, 0, 0x80])
        try torrentData.write(to: torrent)
        let pom = root.appendingPathComponent("module.pom")
        try Data("<artifactId>NeedlePom</artifactId>".utf8).write(to: pom)
        let query = SearchRequest(root: root, query: "needletorrentmetadata", regex: true, includeFiles: true,
                                  includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true)
        let torrentOutcome = try SearchService().search(query)
        XCTAssertEqual(torrentOutcome.results.map(\.entry.url), [torrent])
        XCTAssertEqual(torrentOutcome.results.first?.byteOffset, 65_536)

        let pomOutcome = try SearchService().search(SearchRequest(root: root, query: "needlepom", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(pomOutcome.results.map(\.entry.url), [pom])
    }

    func testContentRegexStreamsAcrossChunksReportsOffsetAndHonorsCaseOption() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("binary-regex.dat")
        var bytes = Data(repeating: 0x2E, count: 65_532)
        bytes.append(Data("NeEdLe-42".utf8))
        bytes.append(Data(repeating: 0, count: 128))
        bytes.append(contentsOf: [0xFE, 0x00])
        try bytes.write(to: file)

        let insensitive = try SearchService().search(SearchRequest(
            root: root, query: "needle-[0-9]+", regex: true, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(insensitive.results.map(\.entry.url), [file])
        XCTAssertEqual(insensitive.results.first?.byteOffset, 65_532)
        XCTAssertTrue(insensitive.results.first?.excerpt?.contains("NeEdLe-42") == true)

        let sensitive = try SearchService().search(SearchRequest(
            root: root, query: "needle-[0-9]+", regex: true, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertTrue(sensitive.results.isEmpty)
    }

    func testContentRegexScansZIPMembersAndReturnsMemberOffsetAndExcerpt() throws {
        let root = try temporaryDirectory()
        let archiveURL = root.appendingPathComponent("regex.zip")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        let data = Data("prefix archiveNeedle-731 suffix".utf8)
        try archive.addEntry(with: "folder/member.bin", type: .file,
                             uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < data.count else { return Data() }
            return data.subdata(in: start..<min(start + size, data.count))
        }

        let outcome = try SearchService().search(SearchRequest(
            root: root, query: "archiveNeedle-[0-9]+", regex: true, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertEqual(outcome.results.map(\.archiveMemberPath), ["folder/member.bin"])
        XCTAssertEqual(outcome.results.first?.byteOffset, 7)
        XCTAssertTrue(outcome.results.first?.excerpt?.contains("archiveNeedle-731") == true)
    }

    func testContentSearchAcceptsZIPCreatedByProductionArchiveWriter() async throws {
        let sourceRoot = try temporaryDirectory()
        let searchRoot = try temporaryDirectory()
        let source = sourceRoot.appendingPathComponent("audit-note.txt")
        let payload = Data("Range Commander audit fixture".utf8)
        try payload.write(to: source)
        let archiveURL = searchRoot.appendingPathComponent("audit-created.zip")
        _ = try await SystemArchiveService().createArchive([source], format: .zip, destination: archiveURL)
        var legacyBytes = try Data(contentsOf: archiveURL)
        XCTAssertLessThan(legacyBytes.count, 10240, "New ZIPs must not contain block padding")
        legacyBytes.append(Data(repeating: 0, count: 10240 - legacyBytes.count))
        try legacyBytes.write(to: searchRoot.appendingPathComponent("legacy-padded.zip"))
        let outcome = try SearchService().search(SearchRequest(
            root: searchRoot, query: "Range Commander audit fixture", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertEqual(outcome.results.map(\.archiveMemberPath), ["audit-note.txt", "audit-note.txt"])
        XCTAssertEqual(outcome.contentFilesRead, 2)
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertEqual(outcome.incompleteReasons, [:])
        XCTAssertFalse(outcome.reachedWorkLimit)
    }

    func testContentRegexScansTARGZCreatedByProductionArchiveWriter() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("payload.bin")
        try Data("prefix TARneedle-903 suffix".utf8).write(to: source)
        let archiveURL = root.appendingPathComponent("payload.tar.gz")
        _ = try await SystemArchiveService().createArchive([source], format: .tarGz, destination: archiveURL)

        let outcome = try SearchService().search(SearchRequest(
            root: root, query: "tarNeedle-[0-9]+", regex: true, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        let member = try XCTUnwrap(outcome.results.first { $0.archiveMemberPath == "payload.bin" })
        XCTAssertTrue(member.displayPath.hasSuffix("!/payload.bin"))
        XCTAssertEqual(member.byteOffset, 7)
        XCTAssertTrue(member.excerpt?.contains("TARneedle-903") == true)
    }

    func testContentRegexReportsInvalidAndUnsupportedExpressions() throws {
        let root = try temporaryDirectory()
        try Data("anything".utf8).write(to: root.appendingPathComponent("input.txt"))
        for expression in ["[", "(foo)\\1"] {
            XCTAssertThrowsError(try SearchService().search(SearchRequest(
                root: root, query: expression, regex: true, includeFiles: true,
                includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))) { error in
                XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("regex"))
            }
        }
    }

    func testContentRegexObservesCancellationBetweenChunks() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("large.bin")
        try Data(repeating: 0x41, count: 8 * 65_536).write(to: file)
        let counter = SearchRegexCancellationCounter()
        let service = SearchService(cancellationCheck: { counter.shouldCancel(after: 5) })
        let request = SearchRequest(root: root, query: "never-found", regex: true, includeFiles: true,
                                    includeDirectories: false, minimumSize: 0, caseSensitive: false,
                                    searchContents: true)
        XCTAssertThrowsError(try service.search(request)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testContentSearchPreservesUnicodeCaseFoldingAndUTF16BOMVariants() throws {
        let root = try temporaryDirectory()
        let utf8 = root.appendingPathComponent("accented.data")
        try Data("préface — résumé — suffix".utf8).write(to: utf8)
        for (name, encoding, bom) in [("little.bin", String.Encoding.utf16LittleEndian, [UInt8(0xFF), 0xFE]),
                                      ("big.bin", String.Encoding.utf16BigEndian, [UInt8(0xFE), 0xFF])] {
            var data = Data(bom)
            data.append("prefix UnicodeNeedle suffix".data(using: encoding)!)
            try data.write(to: root.appendingPathComponent(name))
        }
        let accented = try SearchService().search(SearchRequest(root: root, query: "RÉSUMÉ", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(accented.results.map(\.name), ["accented.data"])
        let utf16 = try SearchService().search(SearchRequest(root: root, query: "unicodeneedle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(Set(utf16.results.map(\.name)), Set(["big.bin", "little.bin"]))
        XCTAssertTrue(utf16.results.allSatisfy { $0.excerpt?.localizedCaseInsensitiveContains("UnicodeNeedle") == true })

        let binary = root.appendingPathComponent("no-bom.bin")
        try Data([0x41, 0x00, 0x42, 0x00, 0xFF]).write(to: binary)
        let raw = try SearchService().search(SearchRequest(root: root, query: "AB", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertFalse(raw.results.contains { $0.entry.url == binary }, "UTF-16 byte patterns must not be applied to non-BOM binary data")
    }

    func testContentSearchReportsMalformedZIPAsIncomplete() throws {
        let root = try temporaryDirectory()
        let malformed = root.appendingPathComponent("truncated.zip")
        let valid = root.appendingPathComponent("valid.zip")
        let archive = try Archive(url: valid, accessMode: .create)
        let payload = Data("broken-central-directory-check".utf8)
        try archive.addEntry(with: "entry.txt", type: .file, uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }
        try Data(contentsOf: valid).dropLast(8).write(to: malformed)
        let outcome = try SearchService().search(SearchRequest(root: root, query: "anything", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertFalse(outcome.results.contains { $0.entry.url == malformed })
        XCTAssertGreaterThan(outcome.incompleteReasons["archive"] ?? 0, 0)
    }

    func testContentSearchAcceptsEOCDSignatureInsideValidZIPComment() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source.zip")
        let archive = try Archive(url: source, accessMode: .create)
        let payload = Data("comment-signature-needle".utf8)
        try archive.addEntry(with: "entry.txt", type: .file, uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }
        let originalBytes = try Data(contentsOf: source)
        let fakeEndRecord: [UInt8] = [0x50, 0x4B, 0x05, 0x06] + Array(repeating: 0, count: 18)
        // This candidate is internally plausible as an empty self-extracting
        // ZIP. It must not hide the containing archive's complete directory.
        var fakeEmptyEndRecord = fakeEndRecord
        let fakeOffset = originalBytes.count
        for byte in 0..<4 { fakeEmptyEndRecord[16 + byte] = UInt8((fakeOffset >> (byte * 8)) & 0xff) }
        let comments = [fakeEndRecord, fakeEmptyEndRecord,
                        fakeEndRecord + Array("ordinary suffix".utf8),
                        Array(repeating: UInt8(0x61), count: 65535 - fakeEndRecord.count) + fakeEndRecord]
        var expectedURLs: Set<URL> = [source]
        for (index, comment) in comments.enumerated() {
            var bytes = originalBytes
            bytes[bytes.count - 2] = UInt8(comment.count & 0xff)
            bytes[bytes.count - 1] = UInt8(comment.count >> 8)
            bytes.append(contentsOf: comment)
            let commented = root.appendingPathComponent("commented-\(index).zip")
            try bytes.write(to: commented)
            expectedURLs.insert(commented)
            // Comments and the older writer's padding must work together too.
            let padded = root.appendingPathComponent("padded-comment-\(index).zip")
            bytes.append(Data(repeating: 0, count: 10239))
            try bytes.write(to: padded)
            expectedURLs.insert(padded)
        }
        let outcome = try SearchService().search(SearchRequest(root: root, query: "comment-signature-needle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertEqual(Set(outcome.results.map(\.entry.url)), expectedURLs)
        XCTAssertTrue(outcome.results.allSatisfy { $0.archiveMemberPath == "entry.txt" })
        XCTAssertEqual(outcome.contentFilesRead, expectedURLs.count)
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertEqual(outcome.incompleteReasons, [:])
    }

    func testContentSearchAcceptsEmptyZIPIncludingSelfExtractingPrefix() throws {
        let root = try temporaryDirectory()
        for (name, prefix) in [("empty.zip", Data()), ("empty-sfx.zip", Data("stub".utf8))] {
            var endRecord: [UInt8] = [0x50, 0x4b, 0x05, 0x06] + Array(repeating: 0, count: 18)
            for byte in 0..<4 { endRecord[16 + byte] = UInt8((prefix.count >> (byte * 8)) & 0xff) }
            var bytes = prefix
            bytes.append(contentsOf: endRecord)
            try bytes.write(to: root.appendingPathComponent(name))
        }
        let outcome = try SearchService().search(SearchRequest(root: root, query: "needle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertTrue(outcome.results.isEmpty)
        XCTAssertEqual(outcome.contentFilesRead, 0)
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertEqual(outcome.incompleteReasons, [:])
    }

    func testContentSearchRejectsCentralDirectoryBeyondDeclaredEntryCount() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("single.zip")
        let archive = try Archive(url: source, accessMode: .create)
        let payload = Data("directory-entry-match".utf8)
        try archive.addEntry(with: "entry.txt", type: .file, uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }
        var bytes = try Data(contentsOf: source)
        guard let endRecord = bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards) else {
            return XCTFail("ZIP end record not found")
        }
        let eocd = endRecord.lowerBound
        func readLE32(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        }
        func writeLE32(_ value: Int, at offset: Int) {
            bytes[offset] = UInt8(value & 0xFF)
            bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
            bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
            bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
        }
        let centralOffset = readLE32(eocd + 16)
        let centralSize = readLE32(eocd + 12)
        let central = Data(bytes[centralOffset..<(centralOffset + centralSize)])
        bytes.replaceSubrange(eocd..<eocd, with: central)
        let shiftedEOCD = eocd + centralSize
        writeLE32(centralSize * 2, at: shiftedEOCD + 12)
        let malformed = root.appendingPathComponent("many-records-one-entry.zip")
        try bytes.write(to: malformed)

        let outcome = try SearchService().search(SearchRequest(root: root, query: "directory-entry-match", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: true, searchContents: true))
        XCTAssertGreaterThan(outcome.incompleteReasons["archive"] ?? 0, 0)
    }

    func testContentSearchCancellationRemainsResponsiveDuringLargeZIPEntry() async throws {
        let root = try temporaryDirectory()
        let archiveURL = root.appendingPathComponent("large.zip")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        let payload = Data(repeating: 0x61, count: 16 * 1_024 * 1_024)
        try archive.addEntry(with: "large.bin", type: .file, uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }
        let request = SearchRequest(root: root, query: "never-present", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true)
        let trigger = ComparisonCancellationTrigger()
        let worker = Task.detached {
            try SearchService().search(request) { _, bytes in
                if bytes > 512 * 1_024 { trigger.cancel() }
            }
        }
        trigger.install { worker.cancel() }
        do {
            _ = try await worker.value
            XCTFail("Expected cancellation while scanning the large ZIP member")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testContentSearchReturnsBoundedExcerptAroundLateUTF8AndUTF16Matches() throws {
        let root = try temporaryDirectory()
        let utf8 = root.appendingPathComponent("late.txt")
        try Data((String(repeating: "prefix ", count: 200) + "LateNeedle" + String(repeating: " suffix", count: 200)).utf8).write(to: utf8)
        let utf16 = root.appendingPathComponent("late-utf16.txt")
        var utf16Bytes = Data([0xFF, 0xFE])
        utf16Bytes.append((String(repeating: "prefix ", count: 200) + "LateNeedle" + String(repeating: " suffix", count: 200)).data(using: .utf16LittleEndian)!)
        try utf16Bytes.write(to: utf16)

        let outcome = try SearchService().search(SearchRequest(root: root, query: "latenEEdle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(Set(outcome.results.map(\.name)), Set(["late.txt", "late-utf16.txt"]))
        for result in outcome.results {
            XCTAssertTrue(result.excerpt?.localizedCaseInsensitiveContains("LateNeedle") == true)
            XCTAssertLessThan(result.excerpt?.count ?? .max, 300)
        }
    }

    func testContentSearchScansCompressedJARMembersWithDistinctPaths() throws {
        let root = try temporaryDirectory()
        let jar = root.appendingPathComponent("sample.jar")
        let archive = try Archive(url: jar, accessMode: .create)
        for (path, text) in [("META-INF/maven/demo/pom.xml", "<version>JARNeedle</version>"),
                             ("com/example/Other.class", "different")] {
            let data = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                let start = Int(position)
                guard start < data.count else { return Data() }
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        let outcome = try SearchService().search(SearchRequest(root: root, query: "jarneedle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertEqual(outcome.results.map(\.archiveMemberPath), ["META-INF/maven/demo/pom.xml"])
        XCTAssertTrue(outcome.results.first?.displayPath.hasSuffix("!/META-INF/maven/demo/pom.xml") == true)
        XCTAssertEqual(outcome.results.first?.entry.url, jar)
        XCTAssertFalse(outcome.reachedWorkLimit)
    }

    func testContentSearchKeepsDuplicateNamesDistinguishableByFullPath() throws {
        let root = try temporaryDirectory()
        let manifest = root.appendingPathComponent("MANIFEST.MF")
        let contents = Data("DuplicateManifestNeedle".utf8)
        try contents.write(to: manifest)

        let jar = root.appendingPathComponent("sample.jar")
        let archive = try Archive(url: jar, accessMode: .create)
        try archive.addEntry(with: "META-INF/MANIFEST.MF", type: .file,
                             uncompressedSize: Int64(contents.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < contents.count else { return Data() }
            return contents.subdata(in: start..<min(start + size, contents.count))
        }

        let outcome = try SearchService().search(SearchRequest(root: root, query: "duplicatemanifestneedle",
            regex: false, includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: false, searchContents: true))

        XCTAssertEqual(outcome.results.count, 2)
        XCTAssertEqual(outcome.results.map(\.name), ["MANIFEST.MF", "MANIFEST.MF"])
        let resultPaths = Set(outcome.results.map(\.displayPath))
        XCTAssertEqual(resultPaths.count, 2)
        XCTAssertTrue(resultPaths.contains { !$0.contains("!/") && $0.hasSuffix("/MANIFEST.MF") })
        XCTAssertTrue(resultPaths.contains { $0.hasSuffix("sample.jar!/META-INF/MANIFEST.MF") })
    }

    func testSearchDisplaysRootRelativePathsForDuplicateNames() throws {
        let root = try temporaryDirectory()
        for directory in ["first", "second"] {
            let folder = root.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("unique needle".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        }
        for (contents, regex, query) in [(false, false, "inside"), (true, false, "needle"), (true, true, "need.e")] {
            let request = SearchRequest(root: root, query: query, regex: regex, includeFiles: true,
                includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: contents)
            let results = try SearchService().search(request).results
            XCTAssertEqual(Set(results.map { $0.relativePath(from: root) }), ["first/inside.txt", "second/inside.txt"])
            XCTAssertTrue(results.allSatisfy { $0.displayPath.hasSuffix("/inside.txt") && $0.displayPath.hasPrefix("/") })
        }
    }

    func testSearchSkipsFileSymlinkWithoutSkippingLaterSiblingDirectories() throws {
        let root = try temporaryDirectory()
        let outside = try temporaryDirectory()
        let outsideFile = outside.appendingPathComponent("linked.txt")
        try Data("Needle Zephyr outside root".utf8).write(to: outsideFile)
        let link = root.appendingPathComponent("a-symlink.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outsideFile.path)
        let directoryLink = root.appendingPathComponent("b-directory-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: directoryLink.path, withDestinationPath: outside.path)

        let nested = root.appendingPathComponent("nested", isDirectory: true)
        let subtree = root.appendingPathComponent("subtree", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: subtree, withIntermediateDirectories: false)
        let meetingNotes = nested.appendingPathComponent("meeting-notes.txt")
        let lowerCase = subtree.appendingPathComponent("lower-case.txt")
        try Data("Needle Zephyr in nested notes".utf8).write(to: meetingNotes)
        try Data("Needle Zephyr in sibling subtree".utf8).write(to: lowerCase)

        let filenameOutcome = try SearchService().search(SearchRequest(
            root: root,
            query: "lower-case",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false
        ))
        XCTAssertEqual(filenameOutcome.results.map(\.entry.url), [lowerCase])

        let contentOutcome = try SearchService().search(SearchRequest(
            root: root,
            query: "Needle Zephyr",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true
        ))
        XCTAssertEqual(Set(contentOutcome.results.map(\.entry.url)), Set([meetingNotes, lowerCase]))
    }

    func testContentSearchObservesCancellation() {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let service = SearchService(cancellationCheck: { true })
        let request = SearchRequest(
            root: root,
            query: "needle",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true
        )

        XCTAssertThrowsError(try service.search(request)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testEmptyContentQueryReturnsPromptlyWithoutReadingFiles() throws {
        let root = try temporaryDirectory()
        try Data("some searchable bytes".utf8).write(to: root.appendingPathComponent("file.pom"))
        let outcome = try SearchService().search(SearchRequest(root: root, query: "", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertTrue(outcome.results.isEmpty)
        XCTAssertEqual(outcome.contentBytesRead, 0)
        XCTAssertEqual(outcome.contentFilesRead, 0)
    }

    func testContentSearchCountsRejectedBytesAgainstTotalReadBudget() throws {
        let root = try temporaryDirectory()
        let binary = root.appendingPathComponent("binary.dat")
        try Data(repeating: 0, count: 8).write(to: binary)
        let matching = root.appendingPathComponent("match.txt")
        try Data("needle!".utf8).write(to: matching)

        let service = SearchService(limits: SearchLimits(
            maxContentFileBytes: 32,
            maxContentBytesPerSearch: 12,
            maxEntriesPerSearch: 100
        ))
        let outcome = try service.search(SearchRequest(
            root: root,
            query: "needle",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true
        ))

        XCTAssertLessThanOrEqual(outcome.results.count, 1)
        XCTAssertEqual(outcome.skippedContentFiles, 0)
        XCTAssertEqual(outcome.contentBytesRead, 12)
        XCTAssertTrue(outcome.reachedWorkLimit)
    }

    func testVectorscanRegexStreamingMatchesAcrossChunks() throws {
        let database = try VectorscanRegexDatabase(pattern: "alpha[0-9]+omega", caseSensitive: true)
        let stream = try database.makeStream()
        try stream.consume(Data("prefix alpha".utf8))
        try stream.consume(Data("1234omega suffix".utf8))
        let range = try stream.finish()
        XCTAssertEqual(range, VectorscanMatchRange(start: 7, end: 21))
    }

    func testUnicodeByteOffsetAccountsForMultiByteUTF8AndUTF16() throws {
        let root = try temporaryDirectory()

        // Cross the 64 KiB chunk boundary with multi-byte UTF-8 characters (2-byte + 4-byte emoji)
        // in textTail so UnicodeTextMatcher.process must measure textTail in UTF-8 bytes.
        let utf8File = root.appendingPathComponent("utf8-emoji.txt")
        let filler = String(repeating: "a", count: 65_500)
        let multiBytePrefix = "řčž😀😀" // 3*2 + 2*4 = 14 UTF-8 bytes, 7 UTF-16 code units
        let expectedUTF8Offset = Int64((filler + multiBytePrefix).utf8.count)
        try Data((filler + multiBytePrefix + "UnicodeOffsetNeedle").utf8).write(to: utf8File)

        // UTF-16LE with 2-byte BOM + surrogate-pair emoji before the match.
        let utf16File = root.appendingPathComponent("utf16-emoji.txt")
        var utf16Data = Data([0xFF, 0xFE])
        let utf16Prefix = "😀ř" // 3 UTF-16 code units = 6 bytes
        utf16Data.append((utf16Prefix + "UnicodeOffsetNeedle").data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16File)

        let outcome = try SearchService().search(SearchRequest(
            root: root,
            query: "unicodeoffsetneedle",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: false,
            searchContents: true
        ))

        let utf8Result = try XCTUnwrap(outcome.results.first { $0.entry.url == utf8File })
        XCTAssertEqual(utf8Result.byteOffset, expectedUTF8Offset)

        let utf16Result = try XCTUnwrap(outcome.results.first { $0.entry.url == utf16File })
        XCTAssertEqual(utf16Result.byteOffset, 2 + Int64(utf16Prefix.utf16.count * 2))
    }

    func testZIP64ArchiveContentSearch() throws {
        let root = try temporaryDirectory()
        let zipURL = root.appendingPathComponent("zip64-fixture.zip")
        let archive = try Archive(url: zipURL, accessMode: .create)
        let payload = Data("prefix zip64-needle-content suffix".utf8)
        try archive.addEntry(with: "folder/zip64.txt", type: .file,
                             uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }

        var bytes = try Data(contentsOf: zipURL)
        guard let eocdRange = bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards) else {
            return XCTFail("EOCD not found")
        }
        let eocdOffset = eocdRange.lowerBound
        func readLE16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func readLE32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) |
            (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        func appendLE16(_ data: inout Data, _ value: UInt16) {
            var le = value.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }
        func appendLE32(_ data: inout Data, _ value: UInt32) {
            var le = value.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func appendLE64(_ data: inout Data, _ value: UInt64) {
            var le = value.littleEndian
            data.append(Data(bytes: &le, count: 8))
        }

        let totalEntries = UInt64(readLE16(eocdOffset + 10))
        let dirSize = UInt64(readLE32(eocdOffset + 12))
        let dirOffset = UInt64(readLE32(eocdOffset + 16))

        var zip64Tail = Data()
        // ZIP64 End of Central Directory Record (56 bytes)
        appendLE32(&zip64Tail, 0x06064b50)
        appendLE64(&zip64Tail, 44)
        appendLE16(&zip64Tail, 45)
        appendLE16(&zip64Tail, 45)
        appendLE32(&zip64Tail, 0)
        appendLE32(&zip64Tail, 0)
        appendLE64(&zip64Tail, totalEntries)
        appendLE64(&zip64Tail, totalEntries)
        appendLE64(&zip64Tail, dirSize)
        appendLE64(&zip64Tail, dirOffset)
        // ZIP64 End of Central Directory Locator (20 bytes)
        appendLE32(&zip64Tail, 0x07064b50)
        appendLE32(&zip64Tail, 0)
        appendLE64(&zip64Tail, UInt64(eocdOffset))
        appendLE32(&zip64Tail, 1)

        var patchedEOCD = Data(bytes[eocdOffset..<(eocdOffset + 22)])
        for i in [8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19] { patchedEOCD[i] = 0xFF }
        bytes.replaceSubrange(eocdOffset..<bytes.count, with: zip64Tail + patchedEOCD)
        try bytes.write(to: zipURL)

        let outcome = try SearchService().search(SearchRequest(
            root: root,
            query: "zip64-needle-content",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: true,
            searchContents: true
        ))

        XCTAssertEqual(outcome.results.map(\.archiveMemberPath), ["folder/zip64.txt"])
        XCTAssertEqual(outcome.incompleteReasons, [:])
    }

    func testByteBudgetPreservesAlreadyFoundExcerpt() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("budget.txt")
        var content = Data("prefix excerpt-budget-needle ".utf8)
        content.append(Data(repeating: 0x41, count: 128 * 1024))
        try content.write(to: file)

        let service = SearchService(limits: SearchLimits(
            maxContentFileBytes: Int.max,
            maxContentBytesPerSearch: 65_536,
            maxEntriesPerSearch: 100
        ))
        let outcome = try service.search(SearchRequest(
            root: root,
            query: "excerpt-budget-needle",
            regex: false,
            includeFiles: true,
            includeDirectories: false,
            minimumSize: 0,
            caseSensitive: true,
            searchContents: true
        ))

        XCTAssertTrue(outcome.reachedWorkLimit)
        let match = try XCTUnwrap(outcome.results.first)
        XCTAssertEqual(match.entry.url, file)
        XCTAssertEqual(match.byteOffset, 7)
        XCTAssertEqual(match.excerpt?.contains("excerpt-budget-needle"), true)
    }

    func testHiddenFilesConsistencyBetweenFilenameAndContentSearch() throws {
        let root = try temporaryDirectory()
        let visible = root.appendingPathComponent("visible.txt")
        let hiddenFile = root.appendingPathComponent(".hidden.txt")
        let hiddenDir = root.appendingPathComponent(".hidden-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: false)
        let nestedInHidden = hiddenDir.appendingPathComponent("inside.txt")

        let payload = Data("hidden-consistency-needle".utf8)
        try payload.write(to: visible)
        try payload.write(to: hiddenFile)
        try payload.write(to: nestedInHidden)

        let filenameDefault = try SearchService().search(SearchRequest(
            root: root, query: ".txt", regex: false, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: false
        ))
        let contentDefault = try SearchService().search(SearchRequest(
            root: root, query: "hidden-consistency-needle", regex: false, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true
        ))
        XCTAssertEqual(Set(filenameDefault.results.map(\.entry.url)), [visible])
        XCTAssertEqual(Set(contentDefault.results.map(\.entry.url)), [visible])

        let filenameIncluded = try SearchService().search(SearchRequest(
            root: root, query: ".txt", regex: false, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: false, includeHidden: true
        ))
        let contentIncluded = try SearchService().search(SearchRequest(
            root: root, query: "hidden-consistency-needle", regex: false, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true, includeHidden: true
        ))
        XCTAssertEqual(Set(filenameIncluded.results.map(\.entry.url)), [visible, hiddenFile, nestedInHidden])
        XCTAssertEqual(Set(contentIncluded.results.map(\.entry.url)), [visible, hiddenFile, nestedInHidden])
    }

    func testContentSearchOpensEachCandidateFileAtMostOnce() async throws {
        let root = try temporaryDirectory()
        let plainText = root.appendingPathComponent("notes.txt")
        try Data("alpha single-open-needle omega".utf8).write(to: plainText)

        let plainBinary = root.appendingPathComponent("blob.bin")
        try Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE, 0x10, 0x20]).write(to: plainBinary)

        let zipArchive = root.appendingPathComponent("sample.zip")
        let zipSource = try temporaryDirectory().appendingPathComponent("zip-entry.txt")
        try Data("zip single-open-needle".utf8).write(to: zipSource)
        _ = try await SystemArchiveService().createArchive([zipSource], format: .zip, destination: zipArchive)

        let magicZip = root.appendingPathComponent("disguised-zip.dat")
        try FileManager.default.copyItem(at: zipArchive, to: magicZip)

        let tarGzArchive = root.appendingPathComponent("sample.tar.gz")
        let tarSource = try temporaryDirectory().appendingPathComponent("tar-entry.txt")
        try Data("targz single-open-needle".utf8).write(to: tarSource)
        _ = try await SystemArchiveService().createArchive([tarSource], format: .tarGz, destination: tarGzArchive)

        let plainTar = root.appendingPathComponent("disguised-tar.raw")
        _ = try await SystemArchiveService().createArchive([tarSource], format: .tar, destination: plainTar)

        let unsupportedByExtension = root.appendingPathComponent("skip.7z")
        try Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x00]).write(to: unsupportedByExtension)

        let unsupportedByMagic = root.appendingPathComponent("disguised-7z.mystery")
        try Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x00]).write(to: unsupportedByMagic)

        final class OpenCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            func open(_ url: URL) -> Int32 {
                let path = url.standardizedFileURL.path
                lock.lock()
                counts[path, default: 0] += 1
                lock.unlock()
                return Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            }
            func count(for url: URL) -> Int {
                lock.lock()
                defer { lock.unlock() }
                return counts[url.standardizedFileURL.path, default: 0]
            }
        }

        let counter = OpenCounter()
        let service = SearchService(fileOpener: { counter.open($0) })
        let outcome = try service.search(SearchRequest(
            root: root, query: "single-open-needle", regex: false,
            includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: true, searchContents: true
        ))

        XCTAssertEqual(counter.count(for: plainText), 1)
        XCTAssertEqual(counter.count(for: plainBinary), 1)
        XCTAssertEqual(counter.count(for: zipArchive), 1)
        XCTAssertEqual(counter.count(for: magicZip), 1)
        XCTAssertEqual(counter.count(for: tarGzArchive), 1)
        XCTAssertEqual(counter.count(for: plainTar), 1)
        XCTAssertEqual(counter.count(for: unsupportedByExtension), 0)
        XCTAssertEqual(counter.count(for: unsupportedByMagic), 1)

        XCTAssertEqual(outcome.results.count, 5)
        XCTAssertEqual(outcome.incompleteReasons["unsupportedArchive"], 2)
    }

    func testVectorscanStopsOnFirstMatchAndSearchSkipsRemainingFileBytes() throws {
        let database = try VectorscanRegexDatabase(pattern: "needle-[0-9]+", caseSensitive: true)

        let earlyStopStream = try database.makeStream(stopOnFirstMatch: true)
        try earlyStopStream.consume(Data("prefix needle-1 middle needle-2".utf8))
        XCTAssertTrue(earlyStopStream.hasTerminated)
        XCTAssertEqual(earlyStopStream.matchRange?.start, 7)
        try earlyStopStream.consume(Data("later needle-999".utf8))
        XCTAssertEqual(earlyStopStream.matchRange?.start, 7)
        let finishedEarly = try earlyStopStream.finish()
        XCTAssertEqual(finishedEarly?.start, 7)

        let fullStream = try database.makeStream(stopOnFirstMatch: false)
        try fullStream.consume(Data("prefix needle-42 suffix".utf8))
        XCTAssertFalse(fullStream.hasTerminated)
        let finishedFull = try fullStream.finish()
        XCTAssertEqual(finishedFull, VectorscanMatchRange(start: 7, end: 16))

        let root = try temporaryDirectory()
        let largeFile = root.appendingPathComponent("large.txt")
        var payload = Data("0123456789needle-123 ".utf8)
        payload.append(Data(repeating: 0x61, count: 1024 * 1024))
        try payload.write(to: largeFile)

        let outcome = try SearchService().search(SearchRequest(
            root: root, query: "needle-[0-9]+", regex: true,
            includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: true, searchContents: true
        ))
        XCTAssertEqual(outcome.results.count, 1)
        XCTAssertEqual(outcome.results.first?.byteOffset, 10)
        XCTAssertTrue(outcome.results.first?.excerpt?.contains("needle-123") == true)
        XCTAssertEqual(outcome.contentBytesRead, 65_536)

        // Verify early regex excerpt capture inside a large archive member too.
        let zipRoot = try temporaryDirectory()
        let zipURL = zipRoot.appendingPathComponent("large-member.zip")
        let archive = try Archive(url: zipURL, accessMode: .create)
        var memberData = Data("0123456789archiveNeedle-99 ".utf8)
        memberData.append(Data(repeating: 0x62, count: 1_200_000))
        try archive.addEntry(with: "big.txt", type: .file,
                             uncompressedSize: Int64(memberData.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < memberData.count else { return Data() }
            return memberData.subdata(in: start..<min(start + size, memberData.count))
        }
        let archiveOutcome = try SearchService().search(SearchRequest(
            root: zipRoot, query: "archiveNeedle-[0-9]+", regex: true,
            includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: true, searchContents: true
        ))
        XCTAssertEqual(archiveOutcome.results.map(\.archiveMemberPath), ["big.txt"])
        XCTAssertEqual(archiveOutcome.results.first?.byteOffset, 10)
        XCTAssertTrue(archiveOutcome.results.first?.excerpt?.contains("archiveNeedle-99") == true)
    }

    // MARK: - Name search (#192)

    /// Creates empty files (and their parent folders) in a fresh temporary folder.
    private func makeNameSearchFixture(_ relativePaths: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderNameSearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for path in relativePaths {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        return root
    }

    private func nameRequest(_ root: URL, _ query: String, caseSensitive: Bool = false,
                             includeDirectories: Bool = false) -> SearchRequest {
        SearchRequest(root: root, query: query, regex: false, includeFiles: true,
                      includeDirectories: includeDirectories, minimumSize: 0, caseSensitive: caseSensitive)
    }

    func testNameSearchIsNotLimitedByVisitedEntryCount() throws {
        let paths = (0..<150).map { "item-\($0).txt" }
            + (0..<25).map { "nested/item-deep-\($0).txt" }
            + (0..<25).map { "nested/more/item-deeper-\($0).txt" }
        let root = try makeNameSearchFixture(paths)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SearchService(limits: SearchLimits(maxContentFileBytes: Int.max,
                                                         maxContentBytesPerSearch: 1_024,
                                                         maxEntriesPerSearch: 50))

        let outcome = try service.search(nameRequest(root, "item"))

        XCTAssertEqual(outcome.results.count, paths.count, "name search must find every match regardless of the entry limit")
        XCTAssertTrue(Set(outcome.results.map { $0.relativePath(from: root) }) == Set(paths), "every fixture path is found once")
        XCTAssertFalse(outcome.reachedWorkLimit)
    }

    func testNameSearchWildcardUsesPanelFilterSemantics() throws {
        let root = try makeNameSearchFixture([
            "a.pdf", "B.PDF", "sub/Doc.Pdf", "pdf-notes.txt",
            "what?.txt", "what1.txt", "star*name.txt", "starXname.txt"
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SearchService()
        func names(_ query: String, caseSensitive: Bool = false) throws -> Set<String> {
            Set(try service.search(nameRequest(root, query, caseSensitive: caseSensitive)).results.map(\.name))
        }

        XCTAssertEqual(try names("*.pdf"), ["a.pdf", "B.PDF", "Doc.Pdf"], "`*` is a wildcard, case-insensitive by default")
        XCTAssertEqual(try names("*.PDF", caseSensitive: true), ["B.PDF"], "Match case is honoured with a wildcard")
        XCTAssertEqual(try names("what?*"), ["what?.txt"], "`?` is literal, as in the panel filter")
        XCTAssertEqual(try names("what?"), ["what?.txt"], "`?` is literal without a wildcard too")
        XCTAssertEqual(try names(#"star\*name"#), ["star*name.txt"], "`\\*` is a literal star")
        XCTAssertEqual(try names("NOTES"), ["pdf-notes.txt"], "a query without `*` stays a case-insensitive substring")
        XCTAssertEqual(try names("NOTES", caseSensitive: true), [])
        XCTAssertEqual(try names("notes", caseSensitive: true), ["pdf-notes.txt"])
    }

    /// #214: a name query with an unescaped `*` must match the whole name.
    func testNameSearchMaskMatchesWholeName() throws {
        let root = try makeNameSearchFixture(["a.pdf", "a.pdf.txt", "banana.pdf", "x*y.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SearchService()
        func names(_ query: String) throws -> Set<String> {
            Set(try service.search(nameRequest(root, query)).results.map(\.name))
        }

        XCTAssertEqual(try names("*.pdf"), ["a.pdf", "banana.pdf"])
        XCTAssertEqual(try names("a*"), ["a.pdf", "a.pdf.txt"])
        XCTAssertEqual(try names("*pdf*"), ["a.pdf", "a.pdf.txt", "banana.pdf"])
        XCTAssertEqual(try names(".pdf"), ["a.pdf", "a.pdf.txt", "banana.pdf"], "Without * the query stays a substring")
        XCTAssertEqual(try names(#"\*"#), ["x*y.txt"], "An escaped * alone stays a substring")
    }

    func testNameSearchStopsAtResultCapAndReportsWorkLimit() throws {
        let root = try makeNameSearchFixture((0..<10).map { "match-\($0).txt" })
        defer { try? FileManager.default.removeItem(at: root) }
        func service(cap: Int) -> SearchService {
            SearchService(limits: SearchLimits(maxContentFileBytes: Int.max, maxContentBytesPerSearch: 1_024,
                                               maxEntriesPerSearch: 100_000, maxNameResults: cap))
        }

        let capped = try service(cap: 3).search(nameRequest(root, "match"))
        XCTAssertEqual(capped.results.count, 3)
        XCTAssertTrue(capped.reachedWorkLimit)

        let exact = try service(cap: 10).search(nameRequest(root, "match"))
        XCTAssertEqual(exact.results.count, 10)
        XCTAssertFalse(exact.reachedWorkLimit, "the cap is reached only when a further match exists")
    }

    func testNameSearchReportsVisitedEntryProgress() throws {
        let root = try makeNameSearchFixture((0..<300).map { "entry-\($0).txt" })
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = NameSearchProgressRecorder()

        _ = try SearchService().search(nameRequest(root, "no-such-name")) { visited, bytes in
            recorder.record(visited: visited, bytes: bytes)
        }

        let reports = recorder.reports
        XCTAssertEqual(reports.first, SearchService.nameProgressInterval, "progress is throttled while the search runs")
        XCTAssertEqual(reports.last, 300, "the final report counts every visited entry")
        XCTAssertFalse(recorder.sawBytes, "name search reads no content")
    }

    func testContentSearchStillStopsAtEntryLimit() throws {
        let root = try makeNameSearchFixture((0..<200).map { "file-\($0).txt" })
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SearchService(limits: SearchLimits(maxContentFileBytes: Int.max,
                                                         maxContentBytesPerSearch: 1_024,
                                                         maxEntriesPerSearch: 50))

        let outcome = try service.search(SearchRequest(root: root, query: "needle", regex: false, includeFiles: true,
                                                       includeDirectories: false, minimumSize: 0, caseSensitive: false,
                                                       searchContents: true))

        XCTAssertTrue(outcome.reachedWorkLimit)
        XCTAssertEqual(outcome.contentFilesRead, 50)
        XCTAssertEqual(SearchLimits.standard.maxEntriesPerSearch, 100_000)
        XCTAssertEqual(SearchLimits.standard.maxContentBytesPerSearch, 4 * 1_024 * 1_024 * 1_024)
        XCTAssertEqual(SearchLimits.standard.maxNameResults, 50_000)
    }

    func testNameSearchObservesCancellation() throws {
        let root = try makeNameSearchFixture(["a.txt", "nested/b.txt"])
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SearchService(cancellationCheck: { true })

        XCTAssertThrowsError(try service.search(nameRequest(root, "*.txt"))) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }
}

private final class NameSearchProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var visitedReports: [Int] = []
    private var bytesSeen = false
    func record(visited: Int, bytes: Int64) {
        lock.lock(); visitedReports.append(visited); if bytes != 0 { bytesSeen = true }; lock.unlock()
    }
    var reports: [Int] { lock.lock(); defer { lock.unlock() }; return visitedReports }
    var sawBytes: Bool { lock.lock(); defer { lock.unlock() }; return bytesSeen }
}
