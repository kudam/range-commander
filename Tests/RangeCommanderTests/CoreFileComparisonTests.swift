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
    func testFileContentComparisonPairsChangesAndMarksInsertionsAndDeletions() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.txt")
        let right = root.appendingPathComponent("right.txt")
        try Data("start\nold-a\nold-b\nend\nremove-me\n".utf8).write(to: left)
        try Data("start\nnew-a\nnew-b\nnew-c\nend\n".utf8).write(to: right)

        let result = try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: left, rightURL: right))

        XCTAssertFalse(result.isIdentical)
        XCTAssertEqual(result.rows.first?.leftChange, .unchanged)
        XCTAssertEqual(result.rows[1].leftChange, .changed)
        XCTAssertEqual(result.rows[1].rightChange, .changed)
        XCTAssertEqual(result.rows[3].rightChange, .inserted)
        XCTAssertTrue(result.rows.contains { $0.leftChange == .deleted && $0.leftText == "remove-me" })
        XCTAssertEqual(result.differenceRowIndices, [1, 5])
    }

    func testFileContentComparisonNormalizesNewlinesAndSupportsUTF16BOM() throws {
        let root = try temporaryDirectory()
        let utf8 = root.appendingPathComponent("utf8.txt")
        let utf16 = root.appendingPathComponent("utf16.txt")
        try Data("first\r\nsecond\r".utf8).write(to: utf8)
        var encodedUTF16 = Data([0xFF, 0xFE])
        encodedUTF16.append("first\nsecond\n".data(using: .utf16LittleEndian)!)
        try encodedUTF16.write(to: utf16)

        let result = try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: utf8, rightURL: utf16))

        XCTAssertTrue(result.isIdentical)
        XCTAssertEqual(result.leftEncoding, .utf8)
        XCTAssertEqual(result.rightEncoding, .utf16LittleEndian)
    }

    func testFileContentComparisonIsCaseAndWhitespaceSensitive() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.txt")
        let right = root.appendingPathComponent("right.txt")
        try Data("Case ".utf8).write(to: left)
        try Data("case".utf8).write(to: right)

        let result = try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: left, rightURL: right))

        XCTAssertFalse(result.isIdentical)
        XCTAssertEqual(result.rows.first?.leftChange, .changed)
        XCTAssertEqual(result.rows.first?.rightChange, .changed)

        try Data("é".utf8).write(to: left)
        try Data("e\u{0301}".utf8).write(to: right)
        let canonicallyEquivalent = try FileContentComparisonService().compare(
            FileContentComparisonRequest(leftURL: left, rightURL: right)
        )
        XCTAssertFalse(canonicallyEquivalent.isIdentical)
    }

    func testAppModelComparesExactlyOneLocalFilePerPanelWithoutChangingPanelState() async throws {
        let leftRoot = try temporaryDirectory()
        let rightRoot = try temporaryDirectory()
        let leftFile = leftRoot.appendingPathComponent("left.txt")
        let rightFile = rightRoot.appendingPathComponent("right.txt")
        let secondFile = leftRoot.appendingPathComponent("second.txt")
        let folder = leftRoot.appendingPathComponent("folder", isDirectory: true)
        try Data("before\nleft-only\n".utf8).write(to: leftFile)
        try Data("before\nright-only\n".utf8).write(to: rightFile)
        try Data("another".utf8).write(to: secondFile)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftPanel = model.leftPanel
        let rightPanel = model.rightPanel
        leftPanel.navigate(to: leftRoot)
        rightPanel.navigate(to: rightRoot)
        try await waitForPanel(leftPanel)
        try await waitForPanel(rightPanel)

        XCTAssertFalse(model.canStartFileContentComparison)
        XCTAssertNotNil(model.fileContentComparisonUnavailableReason)
        leftPanel.selection = [leftFile.path, secondFile.path]
        rightPanel.selection = [rightFile.path]
        XCTAssertFalse(model.canStartFileContentComparison)

        leftPanel.selection = [leftFile.path]
        XCTAssertTrue(model.canStartFileContentComparison)
        let leftDirectoryBefore = leftPanel.directory
        let rightDirectoryBefore = rightPanel.directory
        model.startFileContentComparison()
        for _ in 0..<200 where model.isFileContentComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        guard let presentation = model.fileContentComparisonPresentation,
              case .completed(let result) = presentation.status else {
            return XCTFail("Expected a complete content comparison")
        }
        XCTAssertEqual(result.request.leftURL, leftFile.standardizedFileURL)
        XCTAssertEqual(result.request.rightURL, rightFile.standardizedFileURL)
        XCTAssertEqual(presentation.leftTabID, leftPanel.id)
        XCTAssertEqual(presentation.rightTabID, rightPanel.id)
        XCTAssertTrue(result.rows.contains { $0.leftChange == .changed && $0.rightChange == .changed })
        XCTAssertEqual(leftPanel.directory, leftDirectoryBefore)
        XCTAssertEqual(rightPanel.directory, rightDirectoryBefore)
        XCTAssertEqual(leftPanel.selection, [leftFile.path])
        XCTAssertEqual(rightPanel.selection, [rightFile.path])

        model.dismissFileContentComparison()
        XCTAssertTrue(model.canStartFileByteComparison)
        model.startFileByteComparison()
        for _ in 0..<200 {
            guard let status = model.fileContentComparisonPresentation?.status else { break }
            if case .comparingBytes = status {
                try await Task.sleep(nanoseconds: 5_000_000)
            } else {
                break
            }
        }
        guard let bytePresentation = model.fileContentComparisonPresentation,
              bytePresentation.mode == .bytes,
              case .byteComparisonCompleted(let result) = bytePresentation.status else {
            return XCTFail("Expected a completed byte comparison")
        }
        XCTAssertNotEqual(result, .equal)
        XCTAssertEqual(bytePresentation.request.leftURL, leftFile.standardizedFileURL)
        XCTAssertEqual(bytePresentation.request.rightURL, rightFile.standardizedFileURL)
        XCTAssertEqual(bytePresentation.leftTabID, leftPanel.id)
        XCTAssertEqual(bytePresentation.rightTabID, rightPanel.id)

        model.dismissFileContentComparison()
        model.startFileByteComparison()
        model.cancelFileContentComparison()
        for _ in 0..<200 where model.isFileContentComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard let cancelledPresentation = model.fileContentComparisonPresentation,
              cancelledPresentation.status == .cancelled else {
            return XCTFail("Expected the byte comparison to cancel without a result")
        }

        model.dismissFileContentComparison()
        XCTAssertNil(model.fileContentComparisonPresentation)
        leftPanel.selection = [folder.path]
        XCTAssertFalse(model.canStartFileContentComparison)
    }

    func testFileContentComparisonRejectsSymlinksBinaryAndUnsupportedEncoding() throws {
        let root = try temporaryDirectory()
        let regular = root.appendingPathComponent("regular.txt")
        let link = root.appendingPathComponent("link.txt")
        let binary = root.appendingPathComponent("binary.dat")
        let invalid = root.appendingPathComponent("invalid.txt")
        try Data("safe".utf8).write(to: regular)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        try Data([0x61, 0x00, 0x62]).write(to: binary)
        try Data([0xFF]).write(to: invalid)

        XCTAssertFalse(FileContentComparisonService.isRegularFileWithoutFollowingSymlinks(at: link))
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: link, rightURL: regular))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .unsupportedFile(link.standardizedFileURL))
        }
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: binary, rightURL: regular))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .binaryFile(binary.standardizedFileURL))
        }
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: invalid, rightURL: regular))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .unsupportedEncoding(invalid.standardizedFileURL))
        }
    }

    func testFileContentComparisonEnforcesFileLineAndWorkLimits() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.txt")
        let right = root.appendingPathComponent("right.txt")
        try Data(repeating: 0x61, count: FileContentComparisonService.maximumFileSize + 1).write(to: left)
        try Data("small".utf8).write(to: right)
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .fileTooLarge(left.standardizedFileURL))
        }

        try Data(String(repeating: "x\n", count: FileContentComparisonService.maximumLineCount).utf8).write(to: left)
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .tooManyLines(left.standardizedFileURL))
        }

        let leftLines = (0..<1_500).map { "left-\($0)" }.joined(separator: "\n")
        let rightLines = (0..<1_500).map { "right-\($0)" }.joined(separator: "\n")
        try Data(leftLines.utf8).write(to: left)
        try Data(rightLines.utf8).write(to: right)
        XCTAssertThrowsError(try FileContentComparisonService().compare(FileContentComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileContentComparisonError, .diffTooComplex)
        }
    }

    func testFileContentComparisonChecksCancellationBeforeReading() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.txt")
        let right = root.appendingPathComponent("right.txt")
        try Data("left".utf8).write(to: left)
        try Data("right".utf8).write(to: right)
        let service = FileContentComparisonService()
        let request = FileContentComparisonRequest(leftURL: left, rightURL: right)
        let task = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try service.compare(request)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected a cancelled comparison")
        } catch is CancellationError {
        }
    }

    func testFileByteComparisonUsesExactBinaryBytesAndSupportsEmptyFiles() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.dat")
        let right = root.appendingPathComponent("right.dat")
        let binary = Data([0x00, 0xFF, 0xC3, 0x28, 0x0D, 0x0A])
        try binary.write(to: left)
        try binary.write(to: right)
        let service = FileByteComparisonService()

        XCTAssertTrue(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right)))

        try Data([0x00, 0xFE, 0xC3, 0x28, 0x0D, 0x0A]).write(to: right)
        XCTAssertFalse(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right)))
        try Data().write(to: left)
        try Data().write(to: right)
        XCTAssertTrue(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right)))
    }

    func testFileByteComparisonReportsFirstDifferenceAndPrefixEnd() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let service = FileByteComparisonService()
        let request = FileByteComparisonRequest(leftURL: left, rightURL: right)
        var a = Data(repeating: 0, count: 65538)
        var b = a
        a[1025] = 0x12; b[1025] = 0xFE
        try a.write(to: left); try b.write(to: right)
        XCTAssertEqual(try service.compareDetails(request), .bytes(offset: 1025, left: 0x12, right: 0xFE))
        b = a; b[65536] = 0xAA
        try b.write(to: right)
        XCTAssertEqual(try service.compareDetails(request), .bytes(offset: 65536, left: 0, right: 0xAA))
        b.append(1); b[1025] = 0x33
        try b.write(to: right)
        XCTAssertEqual(try service.compareDetails(request), .bytes(offset: 1025, left: 0x12, right: 0x33))
        b = a; b.append(1); try b.write(to: right)
        XCTAssertEqual(try service.compareDetails(request), .endOfFile(offset: 65538, leftEnded: true))
        try a.write(to: right)
        XCTAssertEqual(try service.compareDetails(request), .equal)
    }

    func testFileByteComparisonRejectsDifferentLengthsAndUnsafeInputs() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let link = root.appendingPathComponent("link")
        let directory = root.appendingPathComponent("directory", isDirectory: true)
        try Data([0x61]).write(to: left)
        try Data([0x61, 0x00]).write(to: right)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: left)
        let service = FileByteComparisonService()

        XCTAssertFalse(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right)))
        for (unsafe, other) in [(link, right), (directory, right)] {
            XCTAssertThrowsError(try service.compare(FileByteComparisonRequest(leftURL: unsafe, rightURL: other))) {
                XCTAssertEqual($0 as? FileByteComparisonError, .unsupportedFile(unsafe.standardizedFileURL))
            }
        }
        let remote = try XCTUnwrap(URL(string: "ftp://example.invalid/file"))
        XCTAssertThrowsError(try service.compare(FileByteComparisonRequest(leftURL: remote, rightURL: right))) {
            XCTAssertEqual($0 as? FileByteComparisonError, .unsupportedFile(remote))
        }
    }

    func testFileByteComparisonEnforcesFourGiBLimitIncludingBoundary() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left.sparse")
        let right = root.appendingPathComponent("right.sparse")
        func createSparseFile(_ url: URL, size: Int64, firstByte: UInt8) throws {
            let descriptor = url.path.withCString { Darwin.open($0, O_CREAT | O_TRUNC | O_RDWR, 0o600) }
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            defer { _ = Darwin.close(descriptor) }
            XCTAssertEqual(Darwin.ftruncate(descriptor, off_t(size)), 0)
            var byte = firstByte
            XCTAssertEqual(Darwin.pwrite(descriptor, &byte, 1, 0), 1)
        }
        try createSparseFile(left, size: FileByteComparisonService.maximumFileSize, firstByte: 0x11)
        try createSparseFile(right, size: FileByteComparisonService.maximumFileSize, firstByte: 0x22)
        XCTAssertFalse(try FileByteComparisonService().compare(FileByteComparisonRequest(leftURL: left, rightURL: right)))

        try createSparseFile(left, size: FileByteComparisonService.maximumFileSize + 1, firstByte: 0x11)
        try createSparseFile(right, size: FileByteComparisonService.maximumFileSize + 1, firstByte: 0x22)
        XCTAssertThrowsError(try FileByteComparisonService().compare(FileByteComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileByteComparisonError, .fileTooLarge(left.standardizedFileURL))
        }
    }

    func testFileByteComparisonDetectsReplacementAfterReading() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let replacement = root.appendingPathComponent("replacement")
        let bytes = Data(repeating: 0x7A, count: 32 * 1024)
        try bytes.write(to: left)
        try bytes.write(to: right)
        try bytes.write(to: replacement)
        let service = FileByteComparisonService(didReadChunk: {
            try? FileManager.default.removeItem(at: left)
            try? FileManager.default.copyItem(at: replacement, to: left)
        })

        XCTAssertThrowsError(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileByteComparisonError, .fileChanged(left.standardizedFileURL))
        }
    }

    func testFileByteComparisonDetectsInPlaceMutationAfterReading() throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let bytes = Data(repeating: 0x7A, count: 32 * 1024)
        try bytes.write(to: left)
        try bytes.write(to: right)
        let service = FileByteComparisonService(didReadChunk: {
            guard let handle = try? FileHandle(forWritingTo: left) else { return }
            defer { try? handle.close() }
            try? handle.seek(toOffset: 0)
            try? handle.write(contentsOf: Data([0x00]))
        })

        XCTAssertThrowsError(try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right))) {
            XCTAssertEqual($0 as? FileByteComparisonError, .fileChanged(left.standardizedFileURL))
        }
    }

    func testFileByteComparisonCanCancelBetweenReadBlocks() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let bytes = Data(repeating: 0x5A, count: 256 * 1024)
        try bytes.write(to: left)
        try bytes.write(to: right)
        let trigger = ComparisonCancellationTrigger()
        let service = FileByteComparisonService(didReadChunk: { trigger.cancel() })
        let gate = TestContinuationGate()
        let task = Task.detached {
            _ = await gate.wait()
            return try service.compare(FileByteComparisonRequest(leftURL: left, rightURL: right))
        }
        trigger.install { task.cancel() }
        gate.release()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation before the next block")
        } catch is CancellationError {
        }
    }

    func testMyersDiffMatchesOptimalLCSAcrossEdgeCasesAndRandomInputs() throws {
        func referenceLCSLength(_ a: [String], _ b: [String]) -> Int {
            let lhs = a.map { $0.unicodeScalars.map(\.value) }
            let rhs = b.map { $0.unicodeScalars.map(\.value) }
            var dp = [Int](repeating: 0, count: rhs.count + 1)
            for i in 0..<lhs.count {
                var prev = 0
                for j in 0..<rhs.count {
                    let temp = dp[j + 1]
                    if lhs[i] == rhs[j] {
                        dp[j + 1] = prev + 1
                    } else {
                        dp[j + 1] = max(dp[j + 1], dp[j])
                    }
                    prev = temp
                }
            }
            return dp[rhs.count]
        }

        let root = try temporaryDirectory()
        let leftURL = root.appendingPathComponent("myers-left.txt")
        let rightURL = root.appendingPathComponent("myers-right.txt")
        let service = FileContentComparisonService()

        var cases: [(String, String)] = [
            ("", ""),
            ("", "a\nb\nc"),
            ("a\nb\nc", ""),
            ("only", "changed"),
            ("a\nb\nc", "x\ny\nz"),
            ("a\nb\nc\nd", "d\nc\nb\na"),
            ("a\na\nb\na\na", "a\nb\nb\na"),
            ((0..<80).map { "line-\($0)" }.joined(separator: "\n"), "line-0\nline-40\nline-79"),
            ("line-0\nline-40\nline-79", (0..<80).map { "line-\($0)" }.joined(separator: "\n")),
            ("é\nkeep", "e\u{0301}\nkeep")
        ]

        // Deterministic LCG generator for 40 varied pseudo-random cases.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextInt(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let alphabet = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta"]
        for _ in 0..<40 {
            let leftCount = nextInt(30) + 1
            let rightCount = nextInt(30) + 1
            let leftText = (0..<leftCount).map { _ in alphabet[nextInt(alphabet.count)] }.joined(separator: "\n")
            let rightText = (0..<rightCount).map { _ in alphabet[nextInt(alphabet.count)] }.joined(separator: "\n")
            cases.append((leftText, rightText))
        }

        for (caseIndex, pair) in cases.enumerated() {
            try Data(pair.0.utf8).write(to: leftURL)
            try Data(pair.1.utf8).write(to: rightURL)
            let result = try service.compare(FileContentComparisonRequest(leftURL: leftURL, rightURL: rightURL))

            let expectedLeft = pair.0.components(separatedBy: "\n")
            let expectedRight = pair.1.components(separatedBy: "\n")
            let reconstructedLeft = result.rows.compactMap(\.leftText)
            let reconstructedRight = result.rows.compactMap(\.rightText)
            XCTAssertEqual(
                reconstructedLeft.map { $0.unicodeScalars.map(\.value) },
                expectedLeft.map { $0.unicodeScalars.map(\.value) },
                "Left reconstruction mismatch on case \(caseIndex)"
            )
            XCTAssertEqual(
                reconstructedRight.map { $0.unicodeScalars.map(\.value) },
                expectedRight.map { $0.unicodeScalars.map(\.value) },
                "Right reconstruction mismatch on case \(caseIndex)"
            )
            XCTAssertEqual(result.rows.compactMap(\.leftLineNumber), Array(1...expectedLeft.count))
            XCTAssertEqual(result.rows.compactMap(\.rightLineNumber), Array(1...expectedRight.count))

            var unchangedCount = 0
            for row in result.rows {
                if row.leftChange == .unchanged || row.rightChange == .unchanged {
                    XCTAssertEqual(row.leftChange, .unchanged)
                    XCTAssertEqual(row.rightChange, .unchanged)
                    XCTAssertEqual(
                        row.leftText?.unicodeScalars.map(\.value),
                        row.rightText?.unicodeScalars.map(\.value)
                    )
                    unchangedCount += 1
                }
            }
            XCTAssertEqual(unchangedCount, referenceLCSLength(expectedLeft, expectedRight),
                           "Non-optimal edit script on case \(caseIndex)")
        }
    }

    func testMyersDiffHandlesLargeFilesWithScatteredEditsQuickly() throws {
        let root = try temporaryDirectory()
        let leftURL = root.appendingPathComponent("large-left.txt")
        let rightURL = root.appendingPathComponent("large-right.txt")

        let baseLines = (0..<12_000).map { "line-\($0)" }
        var rightLines = baseLines
        // Scatter 20 edits from near start to near end (quadratic LCS would require
        // ~144M cells and fail with .diffTooComplex, while Myers runs in O((N+M)D)).
        for index in stride(from: 10, to: 11_990, by: 600) {
            rightLines[index] = "modified-\(index)"
        }
        rightLines.insert("inserted-near-start", at: 25)
        rightLines.remove(at: 11_950)

        try Data(baseLines.joined(separator: "\n").utf8).write(to: leftURL)
        try Data(rightLines.joined(separator: "\n").utf8).write(to: rightURL)

        let started = CFAbsoluteTimeGetCurrent()
        let result = try FileContentComparisonService().compare(
            FileContentComparisonRequest(leftURL: leftURL, rightURL: rightURL)
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        XCTAssertFalse(result.isIdentical)
        XCTAssertEqual(result.rows.compactMap(\.leftText), baseLines)
        XCTAssertEqual(result.rows.compactMap(\.rightText), rightLines)
        XCTAssertTrue(result.rows.contains { $0.rightChange == .inserted && $0.rightText == "inserted-near-start" })
        XCTAssertTrue(result.rows.contains { $0.leftChange == .deleted })
        XCTAssertLessThan(elapsed, 2.0, "Myers diff on 12k lines with ~22 edits should finish quickly (took \(elapsed)s)")
    }
}
