import AppKit
import Darwin
import Foundation
import XCTest
import ZIPFoundation
@testable import RangeCommander

/// #221: read-only Test Archive command — verifies every member through the same
/// libarchive reader as extraction, writes nothing, enforces #193 limits/passwords,
/// distinguishes unsupported from damaged, supports batch and cancellation.
final class ArchiveTestCommandTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ArchiveTestCommandTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    @MainActor
    private func makeLocalPanels(
        in base: URL,
        archiveService: any ArchiveService = SystemArchiveService(),
        defaults: UserDefaults? = nil
    ) async throws -> (AppModel, URL, URL) {
        let left = base.appendingPathComponent("left", isDirectory: true)
        let right = base.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: try defaults ?? isolatedTestDefaults().defaults)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitUntil("left panel") { !model.leftPanel.isLoading && model.leftPanel.directory == left.standardizedFileURL }
        try await waitUntil("right panel") { !model.rightPanel.isLoading && model.rightPanel.directory == right.standardizedFileURL }
        return (model, left.standardizedFileURL, right.standardizedFileURL)
    }

    @MainActor
    private func selectFiles(_ urls: [URL], in panel: PanelModel) async throws {
        panel.load()
        try await waitUntil("panel load") { !panel.isLoading }
        let names = Set(urls.map(\.lastPathComponent))
        panel.selection = Set(panel.entries.filter { names.contains($0.name) }.map(\.id))
        XCTAssertEqual(panel.selectedEntries.count, urls.count)
    }

    @MainActor
    private func waitForMutation(_ model: AppModel, timeout: TimeInterval = 30) async throws {
        try await waitUntil("mutation finish", timeout: timeout) { model.mutationState == nil }
    }

    private func makeArchive(in folder: URL, named name: String, format: ArchiveFormat,
                             files: [String: Data]) async throws -> URL {
        let inputs = root.appendingPathComponent("inputs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: inputs) }
        var sources: [URL] = []
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            let fileURL = inputs.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
            let top = inputs.appendingPathComponent(String(path.split(separator: "/")[0]))
            if !sources.contains(top) { sources.append(top) }
        }
        let destination = folder.appendingPathComponent(name)
        _ = try await SystemArchiveService().createArchive(sources, format: format, destination: destination)
        return destination
    }

    private func fixture(_ name: String, in directory: URL) throws -> URL {
        #if SWIFT_PACKAGE
        let source = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil))
        #else
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
        #endif
        let copy = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    /// Creates a ZIP with an uncompressed stored member and flips one byte strictly inside
    /// that member's payload (never in local or central headers) so CRC validation fails.
    private func makeZIPWithCorruptedMemberPayload(in folder: URL, named name: String,
                                                    corruptedMember: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let archive = try Archive(url: url, accessMode: .create)
        let goodPayload = Data("intact member data\n".utf8)
        let badPayload = Data(repeating: 0x41, count: 256)
        try archive.addEntry(with: "alpha.txt", type: .file, uncompressedSize: Int64(goodPayload.count),
                             compressionMethod: .none, provider: { position, size in
            goodPayload.subdata(in: Int(position)..<Int(position) + size)
        })
        try archive.addEntry(with: corruptedMember, type: .file, uncompressedSize: Int64(badPayload.count),
                             compressionMethod: .none, provider: { position, size in
            badPayload.subdata(in: Int(position)..<Int(position) + size)
        })

        var bytes = try Data(contentsOf: url)
        var offset = 0
        var flipped = false
        while offset + 30 <= bytes.count {
            if bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
               bytes[offset + 2] == 0x03, bytes[offset + 3] == 0x04 {
                let nameLength = Int(bytes[offset + 26]) | (Int(bytes[offset + 27]) << 8)
                let extraLength = Int(bytes[offset + 28]) | (Int(bytes[offset + 29]) << 8)
                let nameStart = offset + 30
                let dataStart = nameStart + nameLength + extraLength
                guard dataStart + 10 < bytes.count else { break }
                let entryName = String(data: bytes[nameStart..<(nameStart + nameLength)], encoding: .utf8)
                if entryName == corruptedMember {
                    bytes[dataStart + 8] ^= 0xFF
                    flipped = true
                    break
                }
            }
            offset += 1
        }
        XCTAssertTrue(flipped, "Expected to locate local header for \(corruptedMember)")
        try bytes.write(to: url, options: .atomic)
        return url
    }

    private struct FolderSnapshot: Equatable {
        struct Entry: Equatable {
            let name: String
            let size: Int64
            let mtimeSec: Int
            let mtimeNsec: Int
        }
        let entries: [Entry]
        let archiveXattrs: [String]
    }

    private func snapshotFolder(_ folder: URL, archive: URL) throws -> FolderSnapshot {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        var entries: [FolderSnapshot.Entry] = []
        for name in names {
            var info = stat()
            let path = folder.appendingPathComponent(name).path
            XCTAssertEqual(path.withCString { lstat($0, &info) }, 0, name)
            entries.append(.init(name: name, size: Int64(info.st_size),
                                 mtimeSec: info.st_mtimespec.tv_sec,
                                 mtimeNsec: info.st_mtimespec.tv_nsec))
        }
        let xattrs = listExtendedAttributes(at: archive)
        return FolderSnapshot(entries: entries, archiveXattrs: xattrs)
    }

    private func listExtendedAttributes(at url: URL) -> [String] {
        let size = url.path.withCString { listxattr($0, nil, 0, XATTR_NOFOLLOW) }
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let read = url.path.withCString { listxattr($0, &buffer, size, XATTR_NOFOLLOW) }
        guard read > 0 else { return [] }
        let bytes = buffer.prefix(read).map { UInt8(bitPattern: $0) }
        return bytes.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }.sorted()
    }

    private func deterministicRandomData(count: Int, seed: UInt64 = 0x1234_5678_9ABC_DEF0) -> Data {
        var payload = Data(count: count)
        var state = seed
        for index in payload.indices {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            payload[index] = UInt8(truncatingIfNeeded: state >> 56)
        }
        return payload
    }

    /// Creates a `.tar` with `SystemArchiveService` and compresses it using the system `/usr/bin/bzip2`.
    private func makeTarBz2(in folder: URL, named name: String, files: [String: Data]) async throws -> URL {
        let tarURL = folder.appendingPathComponent("\(UUID().uuidString).tar")
        _ = try await makeArchive(in: folder, named: tarURL.lastPathComponent, format: .tar, files: files)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bzip2")
        process.arguments = ["-f", tarURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "bzip2 failed with status \(process.terminationStatus)")
        let produced = URL(fileURLWithPath: tarURL.path + ".bz2")
        let destination = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: produced, to: destination)
        return destination
    }

    /// Creates a minimal valid ZIP64 archive by appending ZIP64 EOCD record + locator to a ZIPFoundation archive.
    private func makeZIP64Archive(in folder: URL, named name: String, entryPath: String, payload: Data) throws -> URL {
        let zipURL = folder.appendingPathComponent(name)
        let archive = try Archive(url: zipURL, accessMode: .create)
        try archive.addEntry(with: entryPath, type: .file,
                             uncompressedSize: Int64(payload.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }

        var bytes = try Data(contentsOf: zipURL)
        let eocdRange = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards))
        let eocdOffset = eocdRange.lowerBound
        func readLE16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func readLE32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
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
        appendLE32(&zip64Tail, 0x0606_4b50)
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
        appendLE32(&zip64Tail, 0x0706_4b50)
        appendLE32(&zip64Tail, 0)
        appendLE64(&zip64Tail, UInt64(eocdOffset))
        appendLE32(&zip64Tail, 1)

        var patchedEOCD = Data(bytes[eocdOffset..<(eocdOffset + 22)])
        for i in 8..<20 { patchedEOCD[i] = 0xFF }
        bytes.replaceSubrange(eocdOffset..<bytes.count, with: zip64Tail + patchedEOCD)
        try bytes.write(to: zipURL, options: .atomic)
        return zipURL
    }

    private func appOwnedTempEntries(in tempDir: URL) throws -> Set<String> {
        let prefixes = ["range-commander", "rangecommander", ".range-commander", ".rangecommander"]
        let entries = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        return Set(entries.filter { name in
            let lower = name.lowercased()
            return prefixes.contains { lower.hasPrefix($0) }
        })
    }

    // MARK: - 1. Intact archives

    @MainActor
    func testIntactZIPAndTarGzReportOKWithExactItemAndByteCounts() async throws {
        let files: [String: Data] = [
            "one.txt": Data("hello world".utf8),
            "sub/two.bin": Data(repeating: 0x5A, count: 1024)
        ]
        let expectedBytes = UInt64(files.values.reduce(0) { $0 + $1.count })
        // `one.txt`, `sub` (directory), `sub/two.bin` = 3 entries.
        let expectedItems = 3

        let zip = try await makeArchive(in: root, named: "intact.zip", format: .zip, files: files)
        let tarGz = try await makeArchive(in: root, named: "intact.tar.gz", format: .tarGz, files: files)

        let service = SystemArchiveService()
        let zipResult = try await service.testArchive(zip)
        XCTAssertEqual(zipResult.itemCount, expectedItems)
        XCTAssertEqual(zipResult.bytes, expectedBytes)

        let tarGzResult = try await service.testArchive(tarGz)
        XCTAssertEqual(tarGzResult.itemCount, expectedItems)
        XCTAssertEqual(tarGzResult.bytes, expectedBytes)

        let (model, left, _) = try await makeLocalPanels(in: root)
        let panelZip = left.appendingPathComponent("panel.zip")
        try FileManager.default.copyItem(at: zip, to: panelZip)
        try await selectFiles([panelZip], in: model.leftPanel)
        AppModel.runPrompt = { _ in XCTFail("Unexpected prompt"); return .cancel }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        XCTAssertTrue(model.canPerformMenuCommand(.testArchive))
        model.performMenuCommand(.testArchive)
        XCTAssertEqual(model.mutationState?.progress.kind, .archiveTest)
        try await waitForMutation(model)

        XCTAssertNil(model.errorMessage)
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .completed)
        XCTAssertEqual(transfer.title, L10n.string("mutation.archiveTest"))
        let formattedBytes = ByteCountFormatter.string(fromByteCount: Int64(expectedBytes), countStyle: .file)
        XCTAssertTrue(transfer.detail.contains(L10n.string("archive.test.result.ok", "panel.zip", Int64(expectedItems), formattedBytes)),
                      transfer.detail)
    }

    func testIntactSevenZipFixtureReportsOK() async throws {
        let sevenZip = try fixture("libarchive-7zip-copy.7z", in: root)
        let result = try await SystemArchiveService().testArchive(sevenZip)
        XCTAssertEqual(result.itemCount, 1)
        XCTAssertGreaterThan(result.bytes, 0)
    }

    func testIntactTarBz2ReportsOKWithExactCounts() async throws {
        let files: [String: Data] = [
            "alpha.txt": Data("hello bzip2\n".utf8),
            "nested/blob.bin": deterministicRandomData(count: 64 * 1024, seed: 0xB21D_0001)
        ]
        let expectedBytes = UInt64(files.values.reduce(0) { $0 + $1.count })
        let tarBz2 = try await makeTarBz2(in: root, named: "intact.tar.bz2", files: files)

        let result = try await SystemArchiveService().testArchive(tarBz2)
        XCTAssertEqual(result.itemCount, 3)
        XCTAssertEqual(result.bytes, expectedBytes)
    }

    func testIntactZIP64ReportsOKWithExactCounts() async throws {
        let payload = Data("zip64 integrity verification payload\n".utf8)
        let zip64 = try makeZIP64Archive(in: root, named: "intact-zip64.zip",
                                         entryPath: "folder/zip64.txt", payload: payload)

        let result = try await SystemArchiveService().testArchive(zip64)
        XCTAssertEqual(result.itemCount, 1)
        XCTAssertEqual(result.bytes, UInt64(payload.count))
    }

    // MARK: - 2. Damaged vs Unsupported

    @MainActor
    func testZIPWithFlippedByteInMemberDataReportsDamagedAndNamesMember() async throws {
        let member = "payload/corrupted.bin"
        let broken = try makeZIPWithCorruptedMemberPayload(in: root, named: "bad-crc.zip", corruptedMember: member)

        do {
            _ = try await SystemArchiveService().testArchive(broken)
            XCTFail("Expected CRC/data error for corrupted member")
        } catch let error as ArchiveTestError {
            guard case .damagedEntry(let path, let detail) = error else {
                return XCTFail("Expected damagedEntry, got \(error)")
            }
            XCTAssertEqual(path, member)
            XCTAssertFalse(detail.isEmpty)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedEntry, got \(error)")
        }

        let (model, left, _) = try await makeLocalPanels(in: root)
        let target = left.appendingPathComponent("bad-crc.zip")
        try FileManager.default.copyItem(at: broken, to: target)
        model.startTestArchives([target])
        try await waitForMutation(model)

        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertTrue(transfer.detail.contains("bad-crc.zip"), transfer.detail)
        XCTAssertTrue(transfer.detail.contains(member), transfer.detail)
        XCTAssertTrue(transfer.detail.contains(L10n.string("archive.test.result.damagedMember", "bad-crc.zip", member, "")),
                      transfer.detail)
        XCTAssertEqual(model.errorMessage, transfer.detail)
    }

    @MainActor
    func testTruncatedTarGzReportsDamagedNotUnsupported() async throws {
        var payload = Data(count: 16 * 1024)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for index in payload.indices {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            payload[index] = UInt8(truncatingIfNeeded: state >> 56)
        }
        let intact = try await makeArchive(in: root, named: "full.tar.gz", format: .tarGz,
                                           files: ["blob.bin": payload])
        let fullBytes = try Data(contentsOf: intact)
        XCTAssertGreaterThan(fullBytes.count, 4 * 1024)
        let truncated = root.appendingPathComponent("truncated.tar.gz")
        try fullBytes.prefix(fullBytes.count / 2).write(to: truncated)

        do {
            _ = try await SystemArchiveService().testArchive(truncated)
            XCTFail("Expected truncated TAR.GZ to fail")
        } catch let error as ArchiveTestError {
            switch error {
            case .damagedArchive, .damagedEntry: break
            case .unsupportedFormat, .archiveChanged:
                XCTFail("Truncated TAR.GZ must be damaged, not \(error)")
            }
        } catch ArchiveServiceError.entrySizeMismatch {
            // Also classified as damaged.
        } catch {
            XCTFail("Truncated TAR.GZ must be damaged, got \(error)")
        }

        let (model, _, _) = try await makeLocalPanels(in: root)
        model.startTestArchives([truncated])
        try await waitForMutation(model)
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertFalse(transfer.detail.contains(L10n.string("archive.test.result.unsupported", "truncated.tar.gz", "")),
                       "Truncated TAR.GZ must not be reported as unsupported: \(transfer.detail)")
        XCTAssertTrue(
            transfer.detail.contains(L10n.string("archive.test.result.damaged", "truncated.tar.gz", ""))
                || transfer.detail.contains(L10n.string("archive.test.result.damagedMember", "truncated.tar.gz", "blob.bin", "")),
            transfer.detail
        )
    }

    @MainActor
    func testTarGzWithFlippedTrailerCRCReportsDamaged() async throws {
        let payload = deterministicRandomData(count: 200 * 1024, seed: 0x6F10_C0DE)
        let intact = try await makeArchive(in: root, named: "intact-200k.tar.gz", format: .tarGz,
                                           files: ["random.bin": payload])
        let ok = try await SystemArchiveService().testArchive(intact)
        XCTAssertEqual(ok.itemCount, 1)
        XCTAssertEqual(ok.bytes, UInt64(payload.count))

        var bytes = try Data(contentsOf: intact)
        XCTAssertGreaterThan(bytes.count, 1024)
        // Flip one byte in the 8-byte gzip trailer CRC32 (bytes [count-8 ..< count-4]).
        bytes[bytes.count - 8] ^= 0xFF
        let broken = root.appendingPathComponent("bad-crc.tar.gz")
        try bytes.write(to: broken)

        do {
            _ = try await SystemArchiveService().testArchive(broken)
            XCTFail("Expected TAR.GZ with flipped gzip trailer CRC to fail as damaged")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected archive-level damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }

        let (model, _, _) = try await makeLocalPanels(in: root)
        model.startTestArchives([broken])
        try await waitForMutation(model)
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertTrue(transfer.detail.hasPrefix(L10n.string("archive.test.result.damaged", "bad-crc.tar.gz", "")),
                      transfer.detail)
    }

    @MainActor
    func testTarGzWithFlippedMiddleDeflateByteReportsDamaged() async throws {
        let payload = deterministicRandomData(count: 200 * 1024, seed: 0xDEFA_1234)
        let intact = try await makeArchive(in: root, named: "deflate-200k.tar.gz", format: .tarGz,
                                           files: ["random.bin": payload])
        var bytes = try Data(contentsOf: intact)
        XCTAssertGreaterThan(bytes.count, 100 * 1024)
        bytes[bytes.count / 2] ^= 0xFF
        let broken = root.appendingPathComponent("bad-mid.tar.gz")
        try bytes.write(to: broken)

        do {
            _ = try await SystemArchiveService().testArchive(broken)
            XCTFail("Expected TAR.GZ with flipped middle deflate byte to fail as damaged")
        } catch let error as ArchiveTestError {
            switch error {
            case .damagedArchive, .damagedEntry: break
            case .unsupportedFormat, .archiveChanged:
                XCTFail("Corrupted TAR.GZ must be damaged, not \(error)")
            }
        } catch ArchiveServiceError.entrySizeMismatch {
            // Also classified as damaged.
        } catch {
            XCTFail("Corrupted TAR.GZ must be damaged, got \(error)")
        }
    }

    @MainActor
    func testDamagedTarBz2ReportsDamagedNotUnsupported() async throws {
        let payload = deterministicRandomData(count: 200 * 1024, seed: 0xB2B2_55AA)
        let intact = try await makeTarBz2(in: root, named: "full.tar.bz2", files: ["random.bin": payload])
        var bytes = try Data(contentsOf: intact)
        XCTAssertGreaterThan(bytes.count, 100 * 1024)
        bytes[bytes.count / 2] ^= 0xFF
        let broken = root.appendingPathComponent("damaged.tar.bz2")
        try bytes.write(to: broken)

        do {
            _ = try await SystemArchiveService().testArchive(broken)
            XCTFail("Expected damaged TAR.BZ2 to fail")
        } catch let error as ArchiveTestError {
            switch error {
            case .damagedArchive, .damagedEntry: break
            case .unsupportedFormat, .archiveChanged:
                XCTFail("Damaged TAR.BZ2 must be damaged, not \(error)")
            }
        } catch {
            XCTFail("Damaged TAR.BZ2 must be damaged, got \(error)")
        }

        let (model, _, _) = try await makeLocalPanels(in: root)
        model.startTestArchives([broken])
        try await waitForMutation(model)
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertFalse(transfer.detail.contains(L10n.string("archive.test.result.unsupported", "damaged.tar.bz2", "")),
                       "Damaged TAR.BZ2 must not be reported as unsupported: \(transfer.detail)")
        XCTAssertTrue(transfer.detail.hasPrefix(L10n.string("archive.test.result.damaged", "damaged.tar.bz2", "")),
                      transfer.detail)
    }

    @MainActor
    func testZIPWithMissingEOCDReportsDamaged() async throws {
        // Use ZIPFoundation so local file headers store entry sizes directly (not via data descriptors);
        // without an EOCD check, libarchive streams the local entry and reports OK.
        let intact = root.appendingPathComponent("complete.zip")
        let archive = try Archive(url: intact, accessMode: .create)
        let payload = Data("hello zip\n".utf8)
        try archive.addEntry(with: "hello.txt", type: .file, uncompressedSize: Int64(payload.count),
                             compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < payload.count else { return Data() }
            return payload.subdata(in: start..<min(start + size, payload.count))
        }
        let fullBytes = try Data(contentsOf: intact)
        XCTAssertGreaterThan(fullBytes.count, 22)
        let cutOff = root.appendingPathComponent("no-eocd.zip")
        try fullBytes.dropLast(22).write(to: cutOff)

        do {
            _ = try await SystemArchiveService().testArchive(cutOff)
            XCTFail("Expected ZIP with cut-off EOCD to fail as damaged")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive(let detail) = error else {
                return XCTFail("Expected archive-level damagedArchive, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty)
        } catch {
            XCTFail("Expected ArchiveTestError.damagedArchive, got \(error)")
        }

        let (model, _, _) = try await makeLocalPanels(in: root)
        model.startTestArchives([cutOff])
        try await waitForMutation(model)
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertTrue(transfer.detail.hasPrefix(L10n.string("archive.test.result.damaged", "no-eocd.zip", "")),
                      transfer.detail)
    }

    /// #254: our own archive-level damage reasons are shown in the UI language (Transfers line,
    /// history and error sheet share `formattedLine`), while the raw detail stays English and
    /// libarchive's own details pass through unchanged.
    func testDamagedArchiveReasonsAreLocalizedWhenPresented() {
        let cs = Locale(identifier: "cs")
        let en = Locale(identifier: "en")
        func line(_ detail: String, _ locale: Locale) -> String {
            let outcome = AppModel.classifyTestFailure(ArchiveTestError.damagedArchive(detail), locale: locale)
            return ArchiveTestEntryReport(archiveName: "poskozeny.zip", outcome: outcome).formattedLine(locale: locale)
        }

        let zip = "ZIP central directory is missing or damaged"
        XCTAssertEqual(line(zip, cs), "poskozeny.zip: Poškozený — Centrální adresář ZIP chybí nebo je poškozený")
        XCTAssertEqual(ArchiveTestError.damagedArchive(zip).message(locale: cs),
                       "Archiv je poškozený. (Centrální adresář ZIP chybí nebo je poškozený)")
        XCTAssertEqual(line(zip, en), "poskozeny.zip: Damaged — ZIP central directory is missing or damaged")
        XCTAssertEqual(line("TAR header is damaged", cs), "poskozeny.zip: Poškozený — Hlavička TAR je poškozená")
        XCTAssertEqual(line("Compressed data is damaged", cs),
                       "poskozeny.zip: Poškozený — Komprimovaná data jsou poškozená")
        XCTAssertEqual(line("Compressed data is damaged (CRC mismatch)", cs),
                       "poskozeny.zip: Poškozený — Komprimovaná data jsou poškozená (CRC mismatch)")
        XCTAssertEqual(line("Truncated input file (needed 512 bytes, only 0 available)", cs),
                       "poskozeny.zip: Poškozený — Truncated input file (needed 512 bytes, only 0 available)")
    }

    @MainActor
    func testUnsupportedFilesReportUnsupportedNotDamaged() async throws {
        let plainText = root.appendingPathComponent("notes.zip")
        try Data("This is just plain text, not an archive at all.\n".utf8).write(to: plainText)

        let zeroByte = root.appendingPathComponent("empty.zip")
        try Data().write(to: zeroByte)

        let randomBytes = root.appendingPathComponent("noise.tar")
        try deterministicRandomData(count: 4096, seed: 0x9988_7766).write(to: randomBytes)

        let zstd = root.appendingPathComponent("stream.tar.zst")
        try (Data([0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x00]) + Data(repeating: 0, count: 64)).write(to: zstd)

        // An intact gzip stream whose content is plain text: not an archive, and not damaged.
        let gzipText = root.appendingPathComponent("notes.txt")
        try Data(String(repeating: "Plain text inside a valid gzip stream.\n", count: 200).utf8).write(to: gzipText)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-n", "-f", gzipText.path]
        try gzip.run()
        gzip.waitUntilExit()
        XCTAssertEqual(gzip.terminationStatus, 0)
        let gzippedText = root.appendingPathComponent("text-only.tar.gz")
        try FileManager.default.moveItem(at: URL(fileURLWithPath: gzipText.path + ".gz"), to: gzippedText)

        let encrypted7z = try fixture("libarchive-7zip-encryption.7z", in: root)
        let strongZip = try fixture("libarchive-zip-strong-encryption-partially.zip", in: root)

        var prompts = 0
        AppModel.runPrompt = { _ in prompts += 1; return .cancel }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        let (model, _, _) = try await makeLocalPanels(in: root)
        let files = [plainText, zeroByte, randomBytes, zstd, gzippedText, encrypted7z, strongZip]
        model.startTestArchives(files)
        try await waitForMutation(model)

        XCTAssertEqual(prompts, 0, "Unsupported formats/encryption must not prompt")
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        let lines = transfer.detail.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, files.count, transfer.detail)
        for (line, file) in zip(lines, files) {
            let name = file.lastPathComponent
            XCTAssertTrue(line.hasPrefix(L10n.string("archive.test.result.unsupported", name, "")),
                          "Expected unsupported for \(name), got: \(line)")
            XCTAssertFalse(line.hasPrefix(L10n.string("archive.test.result.damaged", name, "")), line)
        }
    }

    /// Compresses `file` in place with the system `/usr/bin/gzip` and returns the `.gz` URL.
    private func gzipFile(_ file: URL) throws -> URL {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-n", "-f", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return URL(fileURLWithPath: file.path + ".gz")
    }

    func testTARWithDamagedFirstHeaderReportsDamagedNotUnsupported() async throws {
        let tar = try await makeArchive(in: root, named: "first.tar", format: .tar,
                                        files: ["a.txt": Data("alpha".utf8), "b.txt": Data("beta".utf8)])
        var bytes = try Data(contentsOf: tar)
        XCTAssertEqual(Array(bytes[257..<262]), Array("ustar".utf8))
        // The mode field of the first header: its checksum no longer matches.
        bytes[100] ^= 0x01
        try bytes.write(to: tar)
        let compressedSource = root.appendingPathComponent("first-gz.tar")
        try bytes.write(to: compressedSource)
        let compressed = try gzipFile(compressedSource)

        for archive in [tar, compressed] {
            do {
                _ = try await SystemArchiveService().testArchive(archive)
                XCTFail("\(archive.lastPathComponent) must fail")
            } catch let error as ArchiveTestError {
                guard case .damagedArchive = error else {
                    return XCTFail("\(archive.lastPathComponent) must be damaged, not \(error)")
                }
            }
        }
    }

    func testTarGzWithTrailingZeroPaddingIsOKButTrailingGarbageIsDamaged() async throws {
        let intact = try await makeArchive(in: root, named: "padded.tar.gz", format: .tarGz,
                                           files: ["a.txt": Data("alpha".utf8)])
        let expected = try await SystemArchiveService().testArchive(intact)
        let original = try Data(contentsOf: intact)

        try (original + Data(count: 512)).write(to: intact)
        let padded = try await SystemArchiveService().testArchive(intact)
        XCTAssertEqual(padded.itemCount, expected.itemCount)
        XCTAssertEqual(padded.bytes, expected.bytes)

        try (original + Data(count: 100) + Data([0x41]) + Data(count: 10)).write(to: intact)
        do {
            _ = try await SystemArchiveService().testArchive(intact)
            XCTFail("Non-zero data after the last gzip member must be damaged")
        } catch let error as ArchiveTestError {
            guard case .damagedArchive = error else { return XCTFail("Expected damaged, got \(error)") }
        }
    }

    // MARK: - 3. Batch

    @MainActor
    func testBatchContinuesAfterFailureAndReportsEveryArchive() async throws {
        let first = try await makeArchive(in: root, named: "01-good.zip", format: .zip,
                                          files: ["a.txt": Data("alpha".utf8)])
        let second = try makeZIPWithCorruptedMemberPayload(in: root, named: "02-bad.zip",
                                                           corruptedMember: "broken.bin")
        let third = try await makeArchive(in: root, named: "03-good.tar.gz", format: .tarGz,
                                          files: ["b.txt": Data("beta".utf8)])

        let (model, _, _) = try await makeLocalPanels(in: root)
        model.startTestArchives([first, second, third])
        try await waitForMutation(model)

        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        let lines = transfer.detail.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3, transfer.detail)
        XCTAssertTrue(lines[0].hasPrefix("01-good.zip: OK"), lines[0])
        XCTAssertTrue(lines[1].contains("02-bad.zip") && lines[1].contains("broken.bin"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("03-good.tar.gz: OK"), lines[2])
        XCTAssertEqual(model.errorMessage, transfer.detail)
    }

    /// #243: the collapsed Transfers bar keeps the last Test Archive result in one line until a
    /// newer operation starts or finishes; a failed test still raises its error alert.
    @MainActor
    func testCollapsedTransfersBarShowsLastArchiveTestResultUntilNewerOperation() async throws {
        let good = try await makeArchive(in: root, named: "good.zip", format: .zip,
                                         files: ["a.txt": Data("alpha".utf8)])
        let bad = try makeZIPWithCorruptedMemberPayload(in: root, named: "bad.zip", corruptedMember: "broken.bin")
        let (model, _, _) = try await makeLocalPanels(in: root)
        XCTAssertNil(model.collapsedTransferResult)

        model.startTestArchives([good])
        XCTAssertNil(model.collapsedTransferResult, "A running operation replaces the last result")
        try await waitForMutation(model)
        let okRow = try XCTUnwrap(model.completedTransfers.last)
        let okLine = L10n.string("archive.test.result.ok", "good.zip", Int64(1),
                                 ByteCountFormatter.string(fromByteCount: 5, countStyle: .file))
        XCTAssertEqual(okRow.compactDetail, okLine)
        XCTAssertEqual(model.collapsedTransferResult?.id, okRow.id)
        XCTAssertEqual(model.collapsedTransferResult?.singleLineSummary, okLine)
        XCTAssertNil(model.errorMessage)

        model.startTestArchives([good, bad])
        try await waitForMutation(model)
        let failedRow = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(failedRow.outcome, .failed)
        XCTAssertEqual(model.errorMessage, failedRow.detail, "A failed test keeps its error alert")
        let result = try XCTUnwrap(model.collapsedTransferResult)
        XCTAssertEqual(result.id, failedRow.id)
        XCTAssertEqual(result.iconName, "exclamationmark.circle")
        let lines = failedRow.detail.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, failedRow.detail)
        XCTAssertEqual(result.singleLineSummary, lines.joined(separator: " · "))
        XCTAssertTrue(lines[1].contains("bad.zip") && lines[1].contains("broken.bin"), lines[1])

        model.recordCompletedTransfer(title: L10n.string("mutation.copy"), detail: "newer", succeeded: true)
        XCTAssertNil(model.collapsedTransferResult, "A newer row replaces the last test result")
    }

    // MARK: - 4. Cancellation

    @MainActor
    func testCancelStopsLargeArchivePromptlyAndLeavesNothingBehind() async throws {
        let large = root.appendingPathComponent("large.zip")
        let archive = try Archive(url: large, accessMode: .create)
        // 48 MiB of zeros compresses tiny and stays below the 256 MiB expansion confirmation threshold.
        try archive.addEntry(with: "big.bin", type: .file, uncompressedSize: Int64(48 * 1024 * 1024),
                             compressionMethod: .deflate, bufferSize: 64 * 1024) { _, count in
            Data(repeating: 0, count: count)
        }
        let tempDir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        // Create the preferences fixture before measuring archive-related temporary files.
        let defaults = try isolatedTestDefaults().defaults
        let tempBefore = try appOwnedTempEntries(in: tempDir)
        let folderBefore = try snapshotFolder(root, archive: large)

        // Direct service cancel via progress callback ensures deterministic mid-read cancellation.
        let directMidRead = LockedFlag()
        let cancelTask = Task {
            try await SystemArchiveService().testArchive(large) { progress in
                if (progress.completedBytes ?? 0) > 0 {
                    _ = directMidRead.claim()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await cancelTask.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .cancelled)
        }
        XCTAssertTrue(directMidRead.isSet, "Direct cancellation must occur mid-read")

        // Model-level cancellation mid-read via cancelMutation() using an injected wrapper service.
        let wrapper = GatedTestArchiveService()
        let (model, _, _) = try await makeLocalPanels(in: root, archiveService: wrapper, defaults: defaults)
        let second = root.appendingPathComponent("large-2.zip")
        try FileManager.default.copyItem(at: large, to: second)
        let third = root.appendingPathComponent("large-3.zip")
        try FileManager.default.copyItem(at: large, to: third)
        model.startTestArchives([large, second, third])
        try await waitUntil("mid-read progress", timeout: 10) { wrapper.midReadReached }
        let cancelStarted = Date()
        model.cancelMutation()
        try await waitForMutation(model, timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(cancelStarted), 5.0, "Cancel must return promptly")

        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .cancelled)
        XCTAssertNil(model.errorMessage)
        // A read-only test has nothing to roll back, so its row must not claim it did.
        XCTAssertTrue(transfer.detail.hasPrefix(L10n.string("transfers.cancelled")), transfer.detail)
        XCTAssertFalse(transfer.detail.contains(L10n.string("transfers.cancelledRolledBack")), transfer.detail)
        XCTAssertEqual(wrapper.testedArchives, [large], "Remaining archives must not be tested after cancellation")

        // Clean up extra copies before comparing original folder snapshot.
        try? FileManager.default.removeItem(at: second)
        try? FileManager.default.removeItem(at: third)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("left"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("right"))
        XCTAssertEqual(try snapshotFolder(root, archive: large), folderBefore)
        let tempAfter = try appOwnedTempEntries(in: tempDir)
        XCTAssertEqual(tempAfter.subtracting(tempBefore), [], "Test Archive must not create app-owned temp files")
    }

    // MARK: - 5. Writes nothing

    @MainActor
    func testWritesNothingOnOKDamagedAndCancelledRuns() async throws {
        let workDir = root.appendingPathComponent("readonly-check", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: false)
        let intact = try await makeArchive(in: workDir, named: "ok.zip", format: .zip,
                                           files: ["note.txt": Data("unchanged".utf8)])
        let damaged = try makeZIPWithCorruptedMemberPayload(in: workDir, named: "broken.zip",
                                                            corruptedMember: "member.txt")
        let cancellable = workDir.appendingPathComponent("midread-cancel.zip")
        let cancellableArchive = try Archive(url: cancellable, accessMode: .create)
        try cancellableArchive.addEntry(with: "big.bin", type: .file, uncompressedSize: Int64(8 * 1024 * 1024),
                                        compressionMethod: .deflate, bufferSize: 64 * 1024) { _, count in
            Data(repeating: 0, count: count)
        }
        let tempDir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let tempBefore = try appOwnedTempEntries(in: tempDir)

        let intactBefore = try snapshotFolder(workDir, archive: intact)
        _ = try await SystemArchiveService().testArchive(intact)
        XCTAssertEqual(try snapshotFolder(workDir, archive: intact), intactBefore)

        let damagedBefore = try snapshotFolder(workDir, archive: damaged)
        _ = try? await SystemArchiveService().testArchive(damaged)
        XCTAssertEqual(try snapshotFolder(workDir, archive: damaged), damagedBefore)

        let cancelBefore = try snapshotFolder(workDir, archive: cancellable)
        let sawMidRead = LockedFlag()
        let cancelledTask = Task {
            try await SystemArchiveService().testArchive(cancellable) { progress in
                if (progress.completedBytes ?? 0) > 0 {
                    _ = sawMidRead.claim()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected mid-read cancellation")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .cancelled)
        }
        XCTAssertTrue(sawMidRead.isSet, "Cancelled run must cancel after completedBytes > 0")
        XCTAssertEqual(try snapshotFolder(workDir, archive: cancellable), cancelBefore)

        let tempAfter = try appOwnedTempEntries(in: tempDir)
        XCTAssertEqual(tempAfter.subtracting(tempBefore), [], "No app-owned files may be created in temporary directory")
    }

    // MARK: - 6. Password (#193)

    @MainActor
    func testEncryptedZIPPromptsForPasswordRetriesWrongAndContinuesBatchOnDecline() async throws {
        let encrypted = try fixture("libarchive-zip-traditional-encryption.zip", in: root)
        let intact = try await makeArchive(in: root, named: "plain.zip", format: .zip,
                                           files: ["ok.txt": Data("ok".utf8)])

        // 1. Wrong password -> asks again with "incorrect" -> correct password -> OK.
        let (model, _, _) = try await makeLocalPanels(in: root)
        var promptTitles: [String] = []
        var promptButtons: [[String]] = []
        AppModel.runPrompt = { alert in
            promptTitles.append(alert.messageText)
            promptButtons.append(alert.buttons.map(\.title))
            if let field = alert.accessoryView as? NSSecureTextField {
                field.stringValue = promptTitles.count == 1 ? "wrong-pass" : "12345678"
            }
            return .alertFirstButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.startTestArchives([encrypted])
        try await waitForMutation(model)

        XCTAssertEqual(promptTitles, [
            L10n.string("archive.error.passwordRequired"),
            L10n.string("archive.error.incorrectPassword")
        ])
        XCTAssertEqual(promptButtons.first?.first, L10n.string("archive.test.passwordAction"))
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)

        // 2. Declined prompt -> skipped for that archive, second archive still tested.
        AppModel.runPrompt = { _ in .alertSecondButtonReturn }
        model.startTestArchives([encrypted, intact])
        try await waitForMutation(model)

        let batch = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(batch.outcome, .failed)
        let lines = batch.detail.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, batch.detail)
        XCTAssertEqual(lines[0], L10n.string("archive.test.result.skipped",
                                             encrypted.lastPathComponent,
                                             L10n.string("archive.test.skipped.password")))
        XCTAssertTrue(lines[1].hasPrefix("plain.zip: OK"), lines[1])

        // 3. Open encrypted archive in archive panel reuses its password without prompting.
        // Dismiss the batch failure dialog before invoking the next command.
        model.errorMessage = nil
        var openPrompts = 0
        AppModel.runPrompt = { _ in openPrompts += 1; return .cancel }
        model.leftPanel.enterArchive(at: encrypted)
        XCTAssertNil(model.leftPanel.loadError)
        let browser = try XCTUnwrap(model.leftPanel.archiveBrowser)
        try await waitUntil("password request in panel") { browser.passwordRequest == .required }
        browser.submitPassword("12345678")
        try await waitUntil("archive opened") {
            if case .archive = model.leftPanel.archiveNavigationAddress {
                return !browser.isLoading
            }
            return false
        }
        XCTAssertNil(model.leftPanel.loadError)
        XCTAssertNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        model.performMenuCommand(.testArchive)
        try await waitForMutation(model)
        XCTAssertEqual(openPrompts, 0, "Open archive must reuse its unlocked password")
        XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)
        model.leftPanel.leaveArchive()
        try await waitUntil("left archive") { !model.leftPanel.isBrowsingArchive && !model.leftPanel.isLoading }
    }

    // MARK: - 7. Limits (expansion ratio & changed identity)

    @MainActor
    func testHighRatioArchiveRequiresExpansionConfirmationAndDeclineIsNotOK() async throws {
        let bomb = root.appendingPathComponent("ratio.zip")
        let archive = try Archive(url: bomb, accessMode: .create)
        try archive.addEntry(with: "zeros.bin", type: .file, uncompressedSize: Int64(256 * 1024 * 1024),
                             compressionMethod: .deflate, bufferSize: 64 * 1024) { _, count in
            Data(repeating: 0, count: count)
        }

        // Service directly requires confirmation when not approved.
        do {
            _ = try await SystemArchiveService().testArchive(bomb)
            XCTFail("Expected expansionConfirmationRequired")
        } catch ArchiveBrowserError.expansionConfirmationRequired {
            // Expected.
        }

        let (model, _, _) = try await makeLocalPanels(in: root)
        var warnings: [String] = []
        AppModel.runPrompt = { alert in
            warnings.append(alert.messageText)
            return .alertSecondButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }

        model.startTestArchives([bomb])
        try await waitForMutation(model)

        XCTAssertEqual(warnings, [L10n.string("archive.expansion.warning")])
        let transfer = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(transfer.outcome, .failed)
        XCTAssertFalse(transfer.detail.contains("OK"), transfer.detail)
        XCTAssertEqual(transfer.detail, L10n.string("archive.test.result.skipped",
                                                    "ratio.zip",
                                                    L10n.string("archive.test.skipped.expansion")))
    }

    func testArchiveIdentityChangeDuringTestFailsInsteadOfOK() async throws {
        let target = root.appendingPathComponent("mutated.zip")
        let archive = try Archive(url: target, accessMode: .create)
        try archive.addEntry(with: "big.bin", type: .file, uncompressedSize: Int64(8 * 1024 * 1024),
                             compressionMethod: .deflate, bufferSize: 64 * 1024) { _, count in
            Data(repeating: 0x33, count: count)
        }
        let mutated = LockedFlag()
        do {
            _ = try await SystemArchiveService().testArchive(target) { progress in
                if (progress.completedBytes ?? 0) > 0 && mutated.claim() {
                    if let handle = try? FileHandle(forWritingTo: target) {
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: Data("tail".utf8))
                        try? handle.close()
                    }
                }
            }
            XCTFail("Expected identity change failure")
        } catch {
            XCTAssertEqual(error as? ArchiveTestError, .archiveChanged)
        }
    }

    // MARK: - 8. Command availability & shortcuts

    @MainActor
    func testCommandAvailabilityAndShortcutsRegistration() async throws {
        _ = NSApplication.shared
        // Shortcut command registration: no default key, localized title, once in ShortcutSettingsGroups.
        let command = AppShortcuts.Command.testArchive
        XCTAssertNil(command.defaultShortcut)
        let grouped = ShortcutSettingsGroups.all.flatMap(\.commands)
        XCTAssertEqual(grouped.filter { $0 == command }.count, 1)
        for locale in [Locale(identifier: "en"), Locale(identifier: "cs")] {
            XCTAssertNotEqual(L10n.string(command.titleKey, locale: locale), command.titleKey)
        }

        let (model, left, _) = try await makeLocalPanels(in: root)
        let zip = try await makeArchive(in: left, named: "sample.zip", format: .zip,
                                        files: ["a.txt": Data("a".utf8)])
        let txt = left.appendingPathComponent("readme.txt")
        try Data("text".utf8).write(to: txt)
        let folder = left.appendingPathComponent("folder.zip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        // Empty selection -> disabled with reason.
        model.leftPanel.load()
        try await waitUntil("panel reloaded") { !model.leftPanel.isLoading && model.leftPanel.entries.count == 3 }
        model.leftPanel.selection = []
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))

        // Non-archive file -> disabled with reason.
        try await selectFiles([txt], in: model.leftPanel)
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))

        // Folder (even with .zip extension) -> disabled with reason.
        try await selectFiles([folder], in: model.leftPanel)
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))

        // Mixed selection -> disabled with reason.
        try await selectFiles([zip, txt], in: model.leftPanel)
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))

        // Archive file in local panel -> enabled.
        try await selectFiles([zip], in: model.leftPanel)
        XCTAssertNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertTrue(model.canPerformMenuCommand(.testArchive))

        // Modal presented -> disabled with reason.
        model.showSearchSheet = true
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))
        model.showSearchSheet = false

        // Busy mutation -> disabled with reason.
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))
        model.mutationState = nil

        // Open archive in archive panel -> enabled.
        model.leftPanel.enterArchive(at: zip)
        try await waitUntil("archive open") {
            if case .archive = model.leftPanel.archiveNavigationAddress { return true }
            return false
        }
        XCTAssertNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertTrue(model.canPerformMenuCommand(.testArchive))
        model.leftPanel.leaveArchive()

        // Remote panel -> disabled with reason.
        model.leftPanel.attachRemoteReadOnly(at: left, label: "sftp://example")
        XCTAssertNotNil(model.archiveTestUnavailableReason(in: model.leftPanel))
        XCTAssertFalse(model.canPerformMenuCommand(.testArchive))
    }

    // MARK: - 9. Localization

    func testLocalizationKeysExistInEnglishAndCzech() {
        let keys = [
            "action.testArchive",
            "mutation.archiveTest",
            "archive.test.help",
            "archive.test.passwordAction",
            "archive.test.passwordMessage",
            "archive.test.unavailable.modal",
            "archive.test.unavailable.busy",
            "archive.test.unavailable.remote",
            "archive.test.unavailable.selection",
            "archive.test.unavailable.archivesOnly",
            "archive.test.error.unsupportedFormat",
            "archive.test.error.damaged",
            "archive.test.error.damagedEntry",
            "archive.test.error.changed",
            "archive.test.result.ok",
            "archive.test.result.damaged",
            "archive.test.result.damagedMember",
            "archive.test.result.unsupported",
            "archive.test.result.skipped",
            "archive.test.result.failed",
            "archive.test.skipped.password",
            "archive.test.skipped.expansion",
            "archive.test.batchCancelled"
        ]
        for locale in [Locale(identifier: "en"), Locale(identifier: "cs")] {
            for key in keys {
                XCTAssertNotEqual(L10n.string(key, locale: locale), key, "Missing \(key) in \(locale.identifier)")
            }
        }
        XCTAssertTrue(AppHelpView.body(for: "archivesConnections", locale: Locale(identifier: "en")).contains("Test Archive"))
        XCTAssertTrue(AppHelpView.body(for: "archivesConnections", locale: Locale(identifier: "cs")).contains("Otestovat archiv"))
    }

    // MARK: - 10. Panel archive open during refresh (#231)

    @MainActor
    func testEnterArchiveSupersedesInFlightSameFolderRefresh() async throws {
        let folder = root.appendingPathComponent("refresh-supersede", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let zip = try await makeArchive(in: folder, named: "sample.zip", format: .zip,
                                        files: ["inside.txt": Data("ok".utf8)])
        let panel = PanelModel(directory: folder, directoryObserver: DirectoryChangeObserver { _ in -1 })
        try await waitUntil("initial panel load") {
            !panel.isLoading && panel.entries.contains { $0.name == "sample.zip" }
        }

        // Start a plain same-folder refresh and synchronously enter the archive in the same turn.
        panel.refreshListing()
        XCTAssertTrue(panel.isLoading)
        panel.enterArchive(at: zip)

        XCTAssertNotEqual(panel.loadError, L10n.string("archive.open.busy"),
                          "Plain same-folder refresh must not refuse enterArchive with busy error")
        XCTAssertNil(panel.loadError)
        XCTAssertFalse(panel.isLoading)
        let browser = try XCTUnwrap(panel.archiveBrowser, "enterArchive must supersede an in-flight plain refresh")
        try await waitUntil("archive opened") {
            panel.archiveNavigationAddress == .archive(zip.standardizedFileURL, []) && !browser.isLoading
        }
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(browser.items.map(\.name), ["inside.txt"])

        // Leaving an opened archive reloads its containing folder cleanly.
        panel.leaveArchive()
        try await waitUntil("left archive and reloaded folder") {
            !panel.isBrowsingArchive && !panel.isLoading
                && panel.currentNavigationAddress == .directory(folder.standardizedFileURL)
        }
    }

    @MainActor
    func testEnterArchiveRefusesDuringFolderNavigationRestoreChainAndPendingArchiveNavigation() async throws {
        let dirA = root.appendingPathComponent("dir-a", isDirectory: true)
        let dirB = root.appendingPathComponent("dir-b", isDirectory: true)
        let fallbackHome = root.appendingPathComponent("fallback-home", isDirectory: true)
        let missingDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: fallbackHome, withIntermediateDirectories: false)
        let firstZip = try await makeArchive(in: dirA, named: "first.zip", format: .zip,
                                             files: ["one.txt": Data("1".utf8)])
        let secondZip = try await makeArchive(in: dirA, named: "second.zip", format: .zip,
                                              files: ["two.txt": Data("2".utf8)])
        try Data("other".utf8).write(to: dirB.appendingPathComponent("other.txt"))
        try Data("home".utf8).write(to: fallbackHome.appendingPathComponent("home.txt"))

        let panel = PanelModel(directory: dirA, directoryObserver: DirectoryChangeObserver { _ in -1 })
        try await waitUntil("dirA loaded") { !panel.isLoading && panel.entries.count == 2 }

        // 1. Navigation to another folder in flight -> still refused with archive.open.busy.
        panel.navigate(to: dirB)
        XCTAssertTrue(panel.isLoading)
        panel.enterArchive(at: firstZip)
        XCTAssertEqual(panel.loadError, L10n.string("archive.open.busy"))
        XCTAssertNil(panel.archiveBrowser)
        try await waitUntil("navigation to dirB completed") {
            !panel.isLoading && panel.directory == dirB.standardizedFileURL
                && panel.entries.map(\.name) == ["other.txt"]
        }
        XCTAssertFalse(panel.isBrowsingArchive)
        XCTAssertNil(panel.loadError)

        // 2. Session restore chain in flight -> still refused with archive.open.busy.
        let restored = PanelModel(directory: missingDir, restoreFallback: .home(fallbackHome),
                                  directoryObserver: DirectoryChangeObserver { _ in -1 })
        XCTAssertTrue(restored.isLoading)
        restored.enterArchive(at: firstZip)
        XCTAssertEqual(restored.loadError, L10n.string("archive.open.busy"))
        XCTAssertNil(restored.archiveBrowser)
        try await waitUntil("restore chain completed") {
            !restored.isLoading && restored.directory == fallbackHome.standardizedFileURL
                && restored.entries.map(\.name) == ["home.txt"]
        }
        XCTAssertFalse(restored.isBrowsingArchive)

        // 3. Second enterArchive while an archive navigation is already pending -> still refused.
        panel.navigate(to: dirA)
        try await waitUntil("dirA reloaded") { !panel.isLoading && panel.directory == dirA.standardizedFileURL }
        panel.enterArchive(at: firstZip)
        let firstBrowser = try XCTUnwrap(panel.archiveBrowser)
        panel.enterArchive(at: secondZip)
        XCTAssertEqual(panel.loadError, L10n.string("archive.open.busy"))
        XCTAssertTrue(panel.archiveBrowser === firstBrowser,
                      "A second enterArchive must not replace an in-flight archive navigation")
        try await waitUntil("first archive opened") {
            panel.archiveNavigationAddress == .archive(firstZip.standardizedFileURL, []) && !firstBrowser.isLoading
        }
        XCTAssertNil(panel.loadError)
        panel.leaveArchive()
        try await waitUntil("left first archive") { !panel.isBrowsingArchive && !panel.isLoading }
    }

    @MainActor
    func testFailedArchiveOpenAfterSupersededRefreshCatchesUpListingAndKeepsArchiveError() async throws {
        let folder = root.appendingPathComponent("catch-up", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let broken = folder.appendingPathComponent("broken.zip")
        try Data("not a valid archive".utf8).write(to: broken)

        // Inert observer ensures only the catch-up after failed archive open can refresh the listing.
        let panel = PanelModel(directory: folder, directoryObserver: DirectoryChangeObserver { _ in -1 })
        try await waitUntil("initial folder load") {
            !panel.isLoading && panel.entries.map(\.name) == ["broken.zip"]
        }

        try Data("fresh".utf8).write(to: folder.appendingPathComponent("added.txt"))
        panel.refreshListing()
        XCTAssertTrue(panel.isLoading)
        panel.enterArchive(at: broken)
        XCTAssertNotNil(panel.archiveBrowser)
        XCTAssertNotEqual(panel.loadError, L10n.string("archive.open.busy"))

        try await waitUntil("damaged archive failure") {
            !panel.isBrowsingArchive && panel.loadError != nil
        }
        let archiveError = try XCTUnwrap(panel.loadError)
        XCTAssertNotEqual(archiveError, L10n.string("archive.open.busy"))

        try await waitUntil("silent catch-up listing contains added.txt") {
            Set(panel.entries.map(\.name)) == ["added.txt", "broken.zip"]
        }
        XCTAssertEqual(panel.loadError, archiveError, "Silent catch-up must preserve the archive error message")
        XCTAssertFalse(panel.isLoading)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    var isSet: Bool { lock.withLock { set } }
    func claim() -> Bool {
        lock.withLock {
            guard !set else { return false }
            set = true
            return true
        }
    }
}

/// Wraps `SystemArchiveService` to deterministically pause on the first mid-read progress
/// callback (`completedBytes > 0`) until the test cancels the task (bounded), proving that
/// `AppModel.cancelMutation()` interrupts an active read and never starts subsequent archives.
private final class GatedTestArchiveService: ArchiveService, @unchecked Sendable {
    private let wrapped = SystemArchiveService()
    private let lock = NSLock()
    private var _testedArchives: [URL] = []
    private let reached = LockedFlag()

    var midReadReached: Bool { reached.isSet }
    var testedArchives: [URL] { lock.withLock { _testedArchives } }

    func createArchive(_ sources: [URL], format: ArchiveFormat, level: ArchiveCompressionLevel, destination: URL,
                       progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await wrapped.createArchive(sources, format: format, level: level, destination: destination, progress: progress)
    }

    func extractArchive(_ archive: URL, to destination: URL, progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await wrapped.extractArchive(archive, to: destination, progress: progress)
    }

    func extractArchive(_ archive: URL, to destination: URL, layout: ArchiveExtractionLayout,
                        progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await wrapped.extractArchive(archive, to: destination, layout: layout, progress: progress)
    }

    func testArchive(_ archive: URL, progress: ArchiveProgressHandler?) async throws -> ArchiveTestResult {
        lock.withLock { _testedArchives.append(archive) }
        return try await wrapped.testArchive(archive) { [reached] update in
            progress?(update)
            if (update.completedBytes ?? 0) > 0 && reached.claim() {
                let deadline = Date().addingTimeInterval(5.0)
                while !Task.isCancelled && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
    }
}
