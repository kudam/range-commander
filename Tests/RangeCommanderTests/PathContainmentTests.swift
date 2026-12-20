import Foundation
import Darwin
import XCTest
@testable import RangeCommander

/// #271: a slash followed by a combining mark is one Swift Character, so a Character comparison of
/// `root + "/"` misses a child whose name starts with a combining mark. Fixtures are disposable
/// folders in the temporary folder.
final class PathContainmentTests: XCTestCase {
    private let mark = "\u{301}sub"

    func testPathBelowComparesTheSeparatorByItsScalar() {
        XCTAssertEqual("/a/out/x/y".pathBelow("/a/out"), "x/y")
        XCTAssertEqual("/a/out/\u{301}sub".pathBelow("/a/out"), "\u{301}sub")
        XCTAssertEqual("/a/out/\u{301}sub/x".pathBelow("/a/out"), "\u{301}sub/x")
        XCTAssertNil("/a/out2".pathBelow("/a/out"))
        XCTAssertNil("/a/out2/x".pathBelow("/a/out"))
        XCTAssertNil("/a/out\u{301}/x".pathBelow("/a/out"), "Another name: out with a mark")
        XCTAssertEqual("/x".pathBelow("/"), "x")
        XCTAssertEqual("/\u{301}x".pathBelow("/"), "\u{301}x")
        XCTAssertEqual("/a/out/x".pathBelow("/a/out/"), "x")
        XCTAssertEqual("/a/out/\u{301}x".pathBelow("/a/out/"), "\u{301}x")
        XCTAssertNil("/a/out".pathBelow("/a/out"), "Equal paths are not below each other")
        XCTAssertNil("/a/out/".pathBelow("/a/out/"))
        XCTAssertNil("/".pathBelow("/"))
        XCTAssertNil("relative".pathBelow("/"))
        // Another Unicode form of the root is still the root, as before.
        XCTAssertEqual("/cafe\u{301}/x".pathBelow("/caf\u{E9}"), "x")
        // A root that ends with a prepended mark joins the slash into its last Character.
        XCTAssertEqual("/x\u{600}/y".pathBelow("/x\u{600}"), "y")
        XCTAssertTrue("/a/out/\u{301}sub".isPath(below: "/a/out"))
        XCTAssertFalse("/a/out".isPath(below: "/a/out"))
    }

    @MainActor
    func testCopyIntoAFolderWhoseNameStartsWithACombiningMarkIsRefused() async throws {
        for name in ["sub", mark] {
            let (source, target) = try fixture(name)
            let before = try tree(source)
            XCTAssertThrowsError(try SafeFileOperations(history: OperationHistory()).copy([source], to: target)) { error in
                assertUnsafeDestination(error, name)
            }
            XCTAssertEqual(try tree(source), before, name)
            do {
                try await SafeFileOperations(history: OperationHistory()).copyAsync([source], to: target, progress: { _ in })
                XCTFail("\(name): a copy into the folder itself is refused")
            } catch {
                assertUnsafeDestination(error, name)
            }
            XCTAssertEqual(try tree(source), before, name)
        }
    }

    @MainActor
    func testMoveIntoAFolderWhoseNameStartsWithACombiningMarkIsRefused() async throws {
        for name in ["sub", mark] {
            let (source, target) = try fixture(name)
            let before = try tree(source)
            XCTAssertThrowsError(try SafeFileOperations(history: OperationHistory()).move([source], to: target)) { error in
                assertUnsafeDestination(error, name)
            }
            XCTAssertEqual(try tree(source), before, name)
            do {
                try await SafeFileOperations(history: OperationHistory()).moveAsync([source], to: target, progress: { _ in })
                XCTFail("\(name): a move into the folder itself is refused")
            } catch {
                assertUnsafeDestination(error, name)
            }
            XCTAssertEqual(try tree(source), before, name)
        }
    }

    /// The drop planner and the paste check share `transferRefusal`.
    func testDropAndPasteReportIntoItselfForAFolderWhoseNameStartsWithACombiningMark() throws {
        for name in ["sub", mark] {
            let (source, target) = try fixture(name)
            let identity = try FileObjectIdentity.capture(at: source)
            XCTAssertEqual(FileDropPlanner.transferRefusal(urls: [source], identities: [identity], targetDirectory: target,
                                                          allowSameParent: true), .intoItself("source"), name)
            let drag = InternalFileDropSource(panelID: .left, tabID: UUID(), directory: source.deletingLastPathComponent(),
                                              capability: .localFilesystem, url: source, identity: identity)
            XCTAssertTrue(FileDropPlanner.isSameOrDescendantTarget(target, of: drag), name)
            XCTAssertFalse(FileDropPlanner.isSameOrDescendantTarget(source.deletingLastPathComponent()
                .appendingPathComponent("source2", isDirectory: true), of: drag), name)
        }
    }

    // MARK: - Helpers

    /// The refusal of a target inside the source; the asynchronous copy reports it as a clean failure.
    private func assertUnsafeDestination(_ error: Error, _ label: String, line: UInt = #line) {
        if case FileManagerError.unsafeDestination? = error as? FileManagerError { return }
        if let failure = error as? LocalCopyExecutionFailure, failure.disposition == .clean,
           failure.message.hasPrefix(L10n.string("file.error.unsafeDestination", "")) { return }
        XCTFail("\(label): \(error)", line: line)
    }

    /// A folder "source" with a file and a subfolder `name`, which holds a file too.
    private func fixture(_ name: String) throws -> (source: URL, target: URL) {
        let root = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path).resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderContainment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = URL(exactPath: root.path + "/source")
        let target = URL(exactPath: source.path + "/" + name)
        XCTAssertEqual(mkdir(source.path, 0o755), 0)
        XCTAssertEqual(mkdir(target.path, 0o755), 0)
        try Data("top".utf8).write(to: URL(exactPath: source.path + "/top.txt"))
        try Data("inner".utf8).write(to: URL(exactPath: target.path + "/inner.txt"))
        return (source, target)
    }

    /// Every item below `path` by its name bytes, with file contents; links are never followed.
    private func tree(_ path: String) throws -> [String: String] {
        var result: [String: String] = [:]
        guard let handle = opendir(path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(handle) }
        while let entry = readdir(handle) {
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
            guard bytes != [46], bytes != [46, 46] else { continue }
            let child = path + "/" + String(decoding: bytes, as: UTF8.self)
            let key = bytes.map { String($0) }.joined(separator: ".")
            var info = stat()
            guard lstat(child, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                result[key] = "folder"
                for (inner, value) in try tree(child) { result[key + "/" + inner] = value }
            case S_IFREG: result[key] = try Data(contentsOf: URL(exactPath: child)).base64EncodedString()
            default: result[key] = "other"
            }
        }
        return result
    }

    private func tree(_ url: URL) throws -> [String: String] { try tree(url.path) }
}
