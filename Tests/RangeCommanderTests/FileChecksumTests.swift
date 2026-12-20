import Foundation
import XCTest
@testable import RangeCommander

final class FileChecksumTests: XCTestCase {
    func testKnownVectorsAndEmptyFile() throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let vectors: [(String, [ChecksumAlgorithm: String])] = [
            ("", [.sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", .sha1: "da39a3ee5e6b4b0d3255bfef95601890afd80709", .md5: "d41d8cd98f00b204e9800998ecf8427e"]),
            ("abc", [.sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", .sha1: "a9993e364706816aba3e25717850c26c9cd0d89d", .md5: "900150983cd24fb0d6963f7d28e17f72"])
        ]
        for (input, expected) in vectors {
            try Data(input.utf8).write(to: url)
            for (algorithm, digest) in expected {
                XCTAssertEqual(try FileChecksumService().checksum(at: url, algorithm: algorithm), digest)
            }
        }
    }

    func testChangedFileIsRejected() throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 42, count: 100_000).write(to: url)
        let service = FileChecksumService(didReadChunk: { try? Data("replacement".utf8).write(to: url, options: .atomic) })
        XCTAssertThrowsError(try service.checksum(at: url, algorithm: .sha256)) { error in
            XCTAssertEqual(error as? FileByteComparisonError, .fileChanged(url))
        }
    }

    func testCancellation() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 42, count: 100_000).write(to: url)
        let gate = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let task = Task.detached {
            try FileChecksumService(didReadChunk: { gate.signal(); resume.wait() }).checksum(at: url, algorithm: .sha256)
        }
        XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
        task.cancel()
        resume.signal()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
}
