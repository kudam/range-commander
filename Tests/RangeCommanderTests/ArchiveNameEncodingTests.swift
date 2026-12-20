import Foundation
import Darwin
import XCTest
@testable import RangeCommander

/// Issue #194: entry names are read and written byte-exactly. ZIP names without the
/// UTF-8 flag (general-purpose bit 11) that are not valid UTF-8 are decoded as CP852,
/// then CP437. Fixtures are built here from raw bytes and read back by raw parsers.
final class ArchiveNameEncodingTests: XCTestCase {
    private var artifacts: [URL] = []

    override func tearDown() {
        for artifact in artifacts { try? FileManager.default.removeItem(at: artifact) }
        artifacts.removeAll()
        super.tearDown()
    }

    private static let cp852 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosLatin2.rawValue)))
    private static let cp437 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))

    // "Smlouva č. 5.doc" with a precomposed č, and "Příloha.txt" decomposed.
    private let nfcName = "Smlouva \u{10D}. 5.doc"
    private let nfdName = "P\u{72}\u{30C}i\u{301}loha.txt"

    // MARK: - Legacy (non-UTF-8) ZIP names

    @MainActor
    func testLegacyCP852AndCP437ZIPNamesAreDecodedForBrowsingAndExtraction() async throws {
        let contract = "Smlouva \u{10D}. 5.doc"
        let folder = "\u{DA}\u{10D}ty"            // "Účty"
        let german = "M\u{FC}ller.txt"            // CP437 and CP852 share 0x81 for ü
        let contractBytes = try XCTUnwrap(contract.data(using: Self.cp852))
        let folderBytes = try XCTUnwrap(folder.data(using: Self.cp852))
        let germanBytes = try XCTUnwrap(german.data(using: Self.cp437))
        XCTAssertNil(String(data: contractBytes, encoding: .utf8), "The fixture must not be valid UTF-8")
        XCTAssertNil(String(data: germanBytes, encoding: .utf8), "The fixture must not be valid UTF-8")
        let archive = try writeZIP([
            RawZIPEntry(name: Array(folderBytes) + [47], data: Data(), utf8Flag: false),
            RawZIPEntry(name: Array(folderBytes) + [47] + Array(contractBytes), data: Data("contract".utf8), utf8Flag: false),
            RawZIPEntry(name: Array(germanBytes), data: Data("german".utf8), utf8Flag: false)
        ])

        let index = try ArchiveIndex.open(archive)
        XCTAssertTrue(index.convertedLegacyNames)
        XCTAssertEqual(Set(try index.items(in: "").map(\.name)), [folder, german])
        let nested = try index.items(in: key(folder))
        XCTAssertEqual(nested.map { Array($0.name.utf8) }, [Array(contract.utf8)])
        // Selected extraction reads the archive again and must find the entry by the same decoded name.
        let copyDestination = try temporaryDirectory()
        try await ArchiveSelectionTestSupport.extract(nested, of: index, to: copyDestination)
        // The top-level folder is published like in a whole extraction, see the check below.
        XCTAssertEqual(try rawNames(in: copyDestination).map { String(decoding: $0, as: UTF8.self) }, [folder])
        XCTAssertEqual(try rawNames(in: copyDestination.appendingPathComponent(folder)), [Array(contract.utf8)])
        XCTAssertEqual(try Data(contentsOf: copyDestination.appendingPathComponent(folder).appendingPathComponent(contract)),
                       Data("contract".utf8))

        let destination = try temporaryDirectory().appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: destination)
        // Top-level items are published with FileManager, see `testExtractingZIPKeepsNFCAndNFDNameBytesOnDisk`.
        XCTAssertEqual(Set(try rawNames(in: destination).map { String(decoding: $0, as: UTF8.self) }), [folder, german])
        XCTAssertEqual(try rawNames(in: destination.appendingPathComponent(folder)), [Array(contract.utf8)])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(folder).appendingPathComponent(contract)),
                       Data("contract".utf8))
    }

    @MainActor
    func testPanelSaysWhenZIPNamesWereConverted() async throws {
        let bytes = try XCTUnwrap("Smlouva \u{10D}. 5.doc".data(using: Self.cp852))
        let legacy = try writeZIP([RawZIPEntry(name: Array(bytes), data: Data(), utf8Flag: false)])
        let modern = try writeZIP([RawZIPEntry(name: Array("Smlouva \u{10D}. 5.doc".utf8), data: Data(), utf8Flag: true)])
        for (archive, converted) in [(legacy, true), (modern, false)] {
            let panel = PanelModel(directory: archive.deletingLastPathComponent())
            for _ in 0..<1_000 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            panel.enterArchive(at: archive)
            let browser = try XCTUnwrap(panel.archiveBrowser)
            for _ in 0..<1_000 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(browser.errorMessage)
            XCTAssertEqual(browser.items.map(\.name), ["Smlouva \u{10D}. 5.doc"])
            XCTAssertEqual(panel.archiveNamesNotice, converted ? L10n.string("archive.panel.namesConverted") : nil)
        }
    }

    func testUTF8ZIPNamesAreNotReportedAsConverted() throws {
        let archive = try writeZIP([RawZIPEntry(name: Array("caf\u{E9}.txt".utf8), data: Data(), utf8Flag: true)])
        XCTAssertFalse(try ArchiveIndex.open(archive).convertedLegacyNames)
    }

    func testFlaggedUTF8ZIPNameThatIsNotUTF8IsStillRejected() throws {
        let bytes = try XCTUnwrap("Smlouva \u{10D}.doc".data(using: Self.cp852))
        let archive = try writeZIP([RawZIPEntry(name: Array(bytes), data: Data(), utf8Flag: true)])
        XCTAssertThrowsError(try ArchiveIndex.open(archive))
    }

    func testDecodedLegacyNamesPassTheSamePathSafetyChecks() async throws {
        let leaf = Array(try XCTUnwrap("\u{10D}.txt".data(using: Self.cp852)))
        // The browser also rejects a drive letter, as it does for UTF-8 names.
        let driveLetter = try writeZIP([RawZIPEntry(name: Array("C:/".utf8) + leaf, data: Data("x".utf8), utf8Flag: false)])
        XCTAssertThrowsError(try ArchiveIndex.open(driveLetter))
        let unsafeNames: [[UInt8]] = [
            Array("../".utf8) + leaf,
            Array("/".utf8) + leaf,
            Array("folder/../../".utf8) + leaf,
            Array("..\\".utf8) + leaf
        ]
        for name in unsafeNames {
            let archive = try writeZIP([RawZIPEntry(name: name, data: Data("x".utf8), utf8Flag: false)])
            XCTAssertThrowsError(try ArchiveIndex.open(archive), "Browsing must reject \(name)")
            let root = try temporaryDirectory()
            let destination = root.appendingPathComponent("out", isDirectory: true)
            do {
                _ = try await SystemArchiveService().extractArchive(archive, to: destination)
                XCTFail("Extraction must reject \(name)")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }

        // A legacy name that only differs by Unicode form from another entry is a duplicate.
        let first = try XCTUnwrap("\u{10D}.txt".data(using: Self.cp852))
        let duplicate = try writeZIP([
            RawZIPEntry(name: Array(first), data: Data("one".utf8), utf8Flag: false),
            RawZIPEntry(name: Array("c\u{30C}.txt".utf8), data: Data("two".utf8), utf8Flag: true)
        ])
        XCTAssertThrowsError(try ArchiveIndex.open(duplicate)) { error in
            guard case ArchiveBrowserError.duplicateEntry = error else {
                return XCTFail("Expected a normalized duplicate, received \(error)")
            }
        }
    }

    // MARK: - Names written by the app

    func testCreatedZIPKeepsNFCAndNFDNameBytesAndSetsTheUTF8Flag() async throws {
        let (sources, expected) = try makeCzechSources()
        let archive = try temporaryDirectory().appendingPathComponent("czech.zip")
        _ = try await SystemArchiveService().createArchive(sources, format: .zip, destination: archive)

        let entries = try readZIPDirectory(archive)
        XCTAssertEqual(Set(entries.map(\.name)), expected)
        for entry in entries where entry.name.contains(where: { $0 >= 0x80 }) {
            XCTAssertTrue(entry.centralFlags & 0x0800 != 0, "Central bit 11 missing for \(entry.name)")
            XCTAssertTrue(entry.localFlags & 0x0800 != 0, "Local bit 11 missing for \(entry.name)")
            XCTAssertEqual(entry.localName, entry.name)
        }
    }

    func testCreatedTARKeepsNFCAndNFDNameBytes() async throws {
        let (sources, expected) = try makeCzechSources()
        let archive = try temporaryDirectory().appendingPathComponent("czech.tar")
        _ = try await SystemArchiveService().createArchive(sources, format: .tar, destination: archive)

        XCTAssertEqual(Set(try readTARNames(archive)), expected)
    }

    /// The slash before such a name joins it into one Character, which hid the name from a
    /// Character comparison with the common folder and made the archive fail (#271).
    func testCreatedArchivesKeepNamesThatStartWithACombiningMark() async throws {
        let root = try temporaryDirectory()
        let folder = "\u{301}folder", file = "\u{301}top.txt", inner = "\u{200D}inner.txt"
        try createRaw(root.path + "/" + folder, directory: true)
        try createRaw(root.path + "/" + folder + "/" + inner, directory: false)
        try createRaw(root.path + "/" + file, directory: false)
        let sources = [folder, file].map { URL(exactPath: root.path + "/" + $0) }
        let expected: Set<[UInt8]> = [Array(file.utf8), Array((folder + "/" + inner).utf8)]

        let zip = try temporaryDirectory().appendingPathComponent("marks.zip")
        _ = try await SystemArchiveService().createArchive(sources, format: .zip, destination: zip)
        XCTAssertEqual(Set(try readZIPDirectory(zip).map(\.name).filter { $0.last != UInt8(ascii: "/") }), expected)

        let tar = try temporaryDirectory().appendingPathComponent("marks.tar")
        _ = try await SystemArchiveService().createArchive(sources, format: .tar, destination: tar)
        XCTAssertEqual(Set(try readTARNames(tar).filter { $0.last != UInt8(ascii: "/") }), expected)
    }

    // MARK: - Unicode form on extraction

    /// Names inside folders keep their bytes. FileManager publishes the top-level items from the
    /// staging folder and writes their names in NFD, so only canonical equality holds there.
    func testExtractingZIPKeepsNFCAndNFDNameBytesOnDisk() async throws {
        for name in [nfcName, nfdName] {
            let archive = try writeZIP([
                RawZIPEntry(name: Array("Slo\u{17E}ka/".utf8), data: Data(), utf8Flag: true),
                RawZIPEntry(name: Array("Slo\u{17E}ka/".utf8) + Array(name.utf8), data: Data("payload".utf8), utf8Flag: true)
            ])
            let destination = try temporaryDirectory().appendingPathComponent("out", isDirectory: true)
            _ = try await SystemArchiveService().extractArchive(archive, to: destination)

            XCTAssertEqual(try rawNames(in: destination).map { String(decoding: $0, as: UTF8.self) }, ["Slo\u{17E}ka"])
            XCTAssertEqual(try rawNames(in: destination.appendingPathComponent("Slo\u{17E}ka")), [Array(name.utf8)])
        }
    }

    // MARK: - Helpers

    /// Files with a precomposed and a decomposed name, created with raw bytes
    /// (Foundation's file-system representation may change the Unicode form).
    private func makeCzechSources() throws -> (sources: [URL], expected: Set<[UInt8]>) {
        let root = try temporaryDirectory()
        let folderName = "Slo\u{17E}ka"
        try createRaw(root.path + "/" + folderName, directory: true)
        try createRaw(root.path + "/" + folderName + "/" + nfcName, directory: false)
        try createRaw(root.path + "/" + folderName + "/" + nfdName, directory: false)
        try createRaw(root.path + "/" + nfdName, directory: false)
        XCTAssertEqual(Set(try rawNames(in: root)), [Array(folderName.utf8), Array(nfdName.utf8)])
        XCTAssertEqual(Set(try rawNames(in: root.appendingPathComponent(folderName))),
                       [Array(nfcName.utf8), Array(nfdName.utf8)])
        // Like the panel's listing URLs, these keep the name bytes; `URL(fileURLWithPath:)` would not.
        let sources = [URL(exactPath: root.path + "/" + folderName), URL(exactPath: root.path + "/" + nfdName)]
        let expected: Set<[UInt8]> = [
            Array((folderName + "/").utf8),
            Array((folderName + "/" + nfcName).utf8),
            Array((folderName + "/" + nfdName).utf8),
            Array(nfdName.utf8)
        ]
        return (sources, expected)
    }

    private func createRaw(_ path: String, directory: Bool) throws {
        let result = path.withCString { pointer -> Int32 in
            if directory { return mkdir(pointer, 0o755) }
            let fd = open(pointer, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard fd >= 0 else { return -1 }
            _ = "data".withCString { write(fd, $0, 4) }
            return close(fd)
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Directory entry names as stored, read with readdir.
    private func rawNames(in directory: URL) throws -> [[UInt8]] {
        guard let handle = directory.path.withCString({ opendir($0) }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { closedir(handle) }
        var names: [[UInt8]] = []
        while let entry = readdir(handle) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.prefix(Int(entry.pointee.d_namlen)))
            }
            if name != [46], name != [46, 46] { names.append(name) }
        }
        return names
    }

    private struct RawZIPEntry {
        let name: [UInt8]
        let data: Data
        let utf8Flag: Bool
    }

    /// A stored (uncompressed) classic ZIP whose names are the given bytes.
    private func writeZIP(_ entries: [RawZIPEntry]) throws -> URL {
        var output = Data()
        var central = Data()
        func le16(_ value: Int, _ data: inout Data) { data.append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]) }
        func le32(_ value: UInt32, _ data: inout Data) {
            data.append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8(value >> 24)])
        }
        for entry in entries {
            let offset = UInt32(output.count)
            let flags = entry.utf8Flag ? 0x0800 : 0
            let crc = crc32(entry.data)
            let isDirectory = entry.name.last == 47
            le32(0x04034b50, &output); le16(20, &output); le16(flags, &output); le16(0, &output)
            le16(0, &output); le16(0x21, &output); le32(crc, &output)
            le32(UInt32(entry.data.count), &output); le32(UInt32(entry.data.count), &output)
            le16(entry.name.count, &output); le16(0, &output)
            output.append(contentsOf: entry.name)
            output.append(entry.data)

            le32(0x02014b50, &central); le16(20, &central); le16(20, &central); le16(flags, &central)
            le16(0, &central); le16(0, &central); le16(0x21, &central); le32(crc, &central)
            le32(UInt32(entry.data.count), &central); le32(UInt32(entry.data.count), &central)
            le16(entry.name.count, &central); le16(0, &central); le16(0, &central); le16(0, &central)
            le16(0, &central); le32(isDirectory ? 0x10 : 0x20, &central); le32(offset, &central)
            central.append(contentsOf: entry.name)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        le32(0x06054b50, &output); le16(0, &output); le16(0, &output)
        le16(entries.count, &output); le16(entries.count, &output)
        le32(UInt32(central.count), &output); le32(centralOffset, &output); le16(0, &output)
        let url = try temporaryDirectory().appendingPathComponent("names.zip")
        try output.write(to: url)
        return url
    }

    private struct ZIPDirectoryEntry {
        let name: [UInt8]
        let centralFlags: UInt16
        let localFlags: UInt16
        let localName: [UInt8]
    }

    /// Reads names and flags from the central directory and each local header.
    private func readZIPDirectory(_ url: URL) throws -> [ZIPDirectoryEntry] {
        let bytes = [UInt8](try Data(contentsOf: url))
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        guard let eocd = stride(from: bytes.count - 22, through: 0, by: -1).first(where: { u32($0) == 0x06054b50 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var offset = u32(eocd + 16)
        var entries: [ZIPDirectoryEntry] = []
        for _ in 0..<u16(eocd + 10) {
            guard u32(offset) == 0x02014b50 else { throw CocoaError(.fileReadCorruptFile) }
            let nameLength = u16(offset + 28)
            let name = Array(bytes[(offset + 46)..<(offset + 46 + nameLength)])
            let local = u32(offset + 42)
            guard u32(local) == 0x04034b50 else { throw CocoaError(.fileReadCorruptFile) }
            let localName = Array(bytes[(local + 30)..<(local + 30 + u16(local + 26))])
            entries.append(ZIPDirectoryEntry(name: name, centralFlags: UInt16(u16(offset + 8)),
                                             localFlags: UInt16(u16(local + 6)), localName: localName))
            offset += 46 + nameLength + u16(offset + 30) + u16(offset + 32)
        }
        return entries
    }

    /// Entry paths of a TAR: a pax "path" record wins over the ustar prefix and name.
    private func readTARNames(_ url: URL) throws -> [[UInt8]] {
        let bytes = [UInt8](try Data(contentsOf: url))
        func field(_ start: Int, _ length: Int) -> [UInt8] { Array(bytes[start..<(start + length)].prefix { $0 != 0 }) }
        var offset = 0
        var paxPath: [UInt8]?
        var names: [[UInt8]] = []
        while offset + 512 <= bytes.count, bytes[offset..<(offset + 512)].contains(where: { $0 != 0 }) {
            let size = Int(String(decoding: field(offset + 124, 12), as: UTF8.self).trimmingCharacters(in: .whitespaces), radix: 8) ?? 0
            let type = bytes[offset + 156]
            let body = Array(bytes[(offset + 512)..<(offset + 512 + size)])
            if type == UInt8(ascii: "x") {
                var position = 0
                while position < body.count, let space = body[position...].firstIndex(of: 32),
                      let length = Int(String(decoding: body[position..<space], as: UTF8.self)) {
                    let record = Array(body[(space + 1)..<(position + length - 1)])
                    if let equals = record.firstIndex(of: 61), Array(record[..<equals]) == Array("path".utf8) {
                        paxPath = Array(record[(equals + 1)...])
                    }
                    position += length
                }
            } else if type != UInt8(ascii: "g") {
                let prefix = field(offset + 345, 155)
                let name = field(offset, 100)
                names.append(paxPath ?? (prefix.isEmpty ? name : prefix + [47] + name))
                paxPath = nil
            }
            offset += 512 + (size + 511) / 512 * 512
        }
        return names
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb8_8320 : 0) }
        }
        return ~crc
    }

    private func key(_ path: String) -> String { path.utf8.map { String(format: "%02x", $0) }.joined() }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommander-Names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        artifacts.append(url)
        return url
    }
}
