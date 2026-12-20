import Foundation
import XCTest
@testable import RangeCommander

/// Uses functions that the fix for #162 added. Everything that can be tested through an
/// existing API is in `CopyFailureTests`, which also compiles without the fix.
@MainActor
final class CopyOwnershipTests: XCTestCase {
    func testFolderCopyNeverEntersOrClaimsAnExistingFolder() throws {
        for totalBytes in [Int64(4), nil] {
            let (source, target) = try fixture()
            try write(totalBytes == nil ? "" : "data", to: source.appendingPathComponent("file.txt"))
            // Another app creates the destination just before `copyfile` starts.
            let existing = target.appendingPathComponent("folder")
            try write("foreign", to: existing.appendingPathComponent("foreign.txt"))

            let (created, error) = copy(source, to: existing, totalBytes: totalBytes)
            guard case .destinationExists(let url)? = error as? FileManagerError else {
                return XCTFail("Unexpected error: \(String(describing: error))")
            }
            XCTAssertEqual(url.path, existing.path)
            XCTAssertTrue(created.isEmpty, "The copy claimed an item it did not create")
            XCTAssertTrue(FileOperationEngine.removeCreated(created, in: target, identity: try .capture(at: target)))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existing.path), ["foreign.txt"])
        }
    }

    func testCleanupFollowsNoLinksAndNeedsTheOriginalFolder() throws {
        let (source, target) = try fixture()
        for path in ["file.txt", "moved/child.txt", "kept/child.txt"] {
            try write("data", to: source.appendingPathComponent(path))
        }
        let output = target.appendingPathComponent("folder")
        let (created, error) = copy(source, to: output, totalBytes: 12)
        XCTAssertNil(error)
        XCTAssertEqual(created.count, 6)

        // The same files behind a link still have the recorded identities.
        let outside = target.deletingLastPathComponent().appendingPathComponent("outside")
        try FileManager.default.moveItem(at: output.appendingPathComponent("moved"), to: outside)
        try FileManager.default.createSymbolicLink(at: output.appendingPathComponent("moved"), withDestinationURL: outside)

        let wrongFolder = try FileObjectIdentity.capture(at: outside)
        XCTAssertFalse(FileOperationEngine.removeCreated(created, in: target, identity: wrongFolder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("file.txt").path))

        XCTAssertFalse(FileOperationEngine.removeCreated(created, in: target, identity: try .capture(at: target)))
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("child.txt"), encoding: .utf8), "data")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["moved"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: output.appendingPathComponent("moved").path),
                       outside.path)
    }

    /// A descriptor opened for reading makes the real `fcopyfile` fail to write.
    func testWriteErrorWinsOverACancelledTask() async throws {
        try await inKillableProcess {
            let (source, target) = try fixture()
            let input = source.appendingPathComponent("file.txt"), output = target.appendingPathComponent("file.txt")
            try write("data", to: input)
            try write("", to: output)
            let error = await Task.detached { () -> Error? in
                let source = open(input.path, O_RDONLY), destination = open(output.path, O_RDONLY)
                defer { close(source); close(destination) }
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    try FileOperationEngine.copyContents(
                        from: source, to: destination, failure: { FileManagerError.copyFailed(input, $0) }, progress: { _ in })
                    return nil
                } catch { return error }
            }.value
            guard case .copyFailed(let url, EBADF)? = error as? FileManagerError else {
                return XCTFail("Unexpected error: \(String(describing: error))")
            }
            XCTAssertEqual(url.path, input.path)
            XCTAssertEqual(try Data(contentsOf: output), Data())
        }
    }

    private func copy(_ source: URL, to output: URL, totalBytes: Int64?) -> ([CreatedCopyItem], Error?) {
        var created: [CreatedCopyItem] = []
        do {
            try FileOperationEngine.copyDirectory(
                source, to: output, index: 0, count: 1, byteOffset: 0, totalBytes: totalBytes,
                itemSizes: FileOperationEngine.itemSizes(in: source), quarantine: nil,
                created: &created, progress: { _ in })
            return (created, nil)
        } catch { return (created, error) }
    }

    private func fixture() throws -> (source: URL, target: URL) {
        let root = fixtureParent.appendingPathComponent("RCCopyOwnership-\(UUID())")
        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        for directory in [source, target] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (source, target)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
