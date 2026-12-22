import XCTest
@testable import RangeCommander

/// Originals of an unfinished Replace (#286). All items, records and the Trash are in one disposable
/// folder of each test.
@MainActor
final class ReplacedOriginalsTests: XCTestCase {
    private enum Operation: CaseIterable { case copy, move }
    /// `noExchange` is a volume that cannot exchange two items, `crossVolume` a move to another one.
    private enum Volume: CaseIterable { case real, noExchange, crossVolume }
    private static let modes: [(Operation, Volume)] = [(.copy, .real), (.copy, .noExchange), (.move, .real),
                                                       (.move, .noExchange), (.move, .crossVolume)]
    private static let childVariable = "RC_REPLACED_ORIGINALS_TEST_CHILD"

    // MARK: A killed process

    func testKilledCopyIsReportedAtTheNextStart() async throws { try await checkKilled(.copy, .real) }
    func testKilledMoveIsReportedAtTheNextStart() async throws { try await checkKilled(.move, .real) }
    func testKilledCopyWithoutExchangeIsReportedAtTheNextStart() async throws { try await checkKilled(.copy, .noExchange) }
    func testKilledMoveWithoutExchangeIsReportedAtTheNextStart() async throws { try await checkKilled(.move, .noExchange) }
    func testKilledMoveToAnotherVolumeIsReportedAtTheNextStart() async throws { try await checkKilled(.move, .crossVolume) }

    /// The child stops when all new items are published and the first original should go to the Trash.
    private func checkKilled(_ operation: Operation, _ volume: Volume) async throws {
        try await killChild(prepare: { root in
            try self.put("a", in: root)
            try self.put("b", in: root)
        }, child: { root in
            var calls = self.calls(in: root, volume)
            calls.trash = { _ in Self.stopHere(root) }
            try await self.run(operation, ["a", "b"], in: root, calls)
        }, whileRunning: { root in
            // Another instance looks while this operation is running.
            let found = await ReplacedOriginals.scan(directory: self.journals(root))
            XCTAssertEqual(found, [], "A running operation is not reported")
            XCTAssertEqual(try self.records(root).count, 1)
        }, afterwards: { root in
            let hidden = try self.hiddenItems(root)
            XCTAssertEqual(hidden.mapValues { self.text($0) }, ["a": "original a", "b": "original b"],
                           "The originals really are in the hidden folders")
            XCTAssertEqual(self.text(root.appendingPathComponent("target/a")), "new a")
            XCTAssertEqual(self.text(root.appendingPathComponent("target/b")), "new b")

            let before = try self.state(root)
            let model = try self.model(root)
            try? await self.waitUntil("the sheet") { model.replacedOriginalsPresentation != nil }
            let shown = model.replacedOriginalsPresentation?.originals ?? []
            XCTAssertEqual(shown.map(\.name), ["a", "b"], "The next start reports the originals")
            XCTAssertEqual(shown.map { physicalPath($0.url) }, ["a", "b"].compactMap { hidden[$0].map(physicalPath) })
            XCTAssertEqual(try self.state(root), before, "Nothing is restored, moved or deleted")
        })
    }

    /// The record is already saved, but the hidden folder still holds the new copy.
    func testKillJustBeforeTheExchangeReportsNothing() async throws {
        try await killChild(prepare: { root in try self.put("a", in: root) }, child: { root in
            var calls = self.calls(in: root, .real)
            calls.swap = { _, _ in Self.stopHere(root); return EIO }
            try await self.run(.copy, ["a"], in: root, calls)
        }, afterwards: { root in
            XCTAssertEqual(try self.hiddenItems(root).mapValues { self.text($0) }, ["a": "new a"])
            XCTAssertEqual(self.text(root.appendingPathComponent("target/a")), "original a")
            XCTAssertEqual(try self.records(root).count, 1)
            let before = try self.state(root)
            let found = await ReplacedOriginals.scan(directory: self.journals(root))
            XCTAssertEqual(found, [], "The new copy is not the original")
            XCTAssertEqual(try self.state(root), before)
            XCTAssertEqual(try self.records(root), [])
        })
    }

    /// A move exchanges the source and the original first. Until the original is set aside, it is in
    /// the place of the source and the hidden folder is empty.
    func testKillJustAfterTheExchangeReportsTheOriginalInThePlaceOfTheSource() async throws {
        try await killChild(prepare: { root in
            try self.put("a", in: root)
            for (folder, content) in [("source", "new b"), ("target", "original b")] {
                let item = root.appendingPathComponent(folder + "/b")
                try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                try Data(content.utf8).write(to: item.appendingPathComponent("inside"))
            }
        }, child: { root in
            try await self.run(.move, ["a", "b"], in: root, self.calls(in: root, .real), fault: { step, source, _ in
                if step == "exchangePublished", source.lastPathComponent == "b" { Self.stopHere(root) }
            })
        }, whileRunning: { root in
            let found = await ReplacedOriginals.scan(directory: self.journals(root))
            XCTAssertEqual(found, [], "A running operation is not reported")
            XCTAssertEqual(try self.records(root).count, 1)
        }, afterwards: { root in
            let hidden = try self.hiddenItems(root), source = root.appendingPathComponent("source/b")
            XCTAssertEqual(hidden.mapValues { self.text($0) }, ["a": "original a"])
            XCTAssertEqual(self.text(source.appendingPathComponent("inside")), "original b")
            XCTAssertEqual(self.text(root.appendingPathComponent("target/b/inside")), "new b")

            let before = try self.state(root)
            for _ in 0..<2 {
                let found = await ReplacedOriginals.scan(directory: self.journals(root))
                XCTAssertEqual(found.map(\.name), ["a", "b"], "The original in the place of the source is reported")
                XCTAssertEqual(found.map { physicalPath($0.url) }, [hidden["a"], source].compactMap { $0.map(physicalPath) })
                XCTAssertEqual(try self.state(root), before, "Nothing is restored, moved or deleted")
                XCTAssertEqual(try self.records(root).count, 1)
            }
            // Another item, or a link to the original, is not the original.
            let away = root.appendingPathComponent("away")
            try FileManager.default.moveItem(at: source, to: away)
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: away)
            let found = await ReplacedOriginals.scan(directory: self.journals(root))
            XCTAssertEqual(found.map(\.name), ["a"])
        })
    }

    // MARK: Batches that end

    func testSuccessCancellationAndRollbackLeaveNoRecord() async throws {
        enum End: CaseIterable { case success, cancelled, cancelledQuestion, failedTrash }
        for (operation, volume) in Self.modes {
            for end in End.allCases {
                let root = try makeRoot(), description = "\(operation) \(volume) \(end)"
                for name in ["a", "b", "c"] { try put(name, in: root) }
                let before = try contents(root)
                var calls = calls(in: root, volume)
                let trash = calls.trash, recorded = OnceFlag(), journals = journals(root)
                calls.trash = { item in
                    let names = (try? listedNames(atPath: journals.path)) ?? []
                    if names.count == 1 { _ = recorded.claim() }
                    if end == .failedTrash, item.lastPathComponent == "b" { throw Injected() }
                    if end == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                    return try trash(item)
                }
                let failure = await Task { () -> Error? in
                    do {
                        try await self.run(operation, ["a", "b", "c"], in: root, calls) { source, _ in
                            let cancels = end == .cancelledQuestion && source.lastPathComponent == "c"
                            return CopyConflictDecision(choice: cancels ? .cancel : .replace)
                        }
                        return nil
                    } catch { return error }
                }.value
                XCTAssertEqual(failure == nil, end == .success, "\(description): \(String(describing: failure))")
                XCTAssertEqual(recorded.isClaimed, end != .cancelledQuestion, "\(description): recorded while it ran")
                XCTAssertEqual(try records(root), [], description)
                XCTAssertEqual(try hiddenItems(root).count, 0, description)
                if end != .success { XCTAssertEqual(try contents(root), before, description) }
            }
        }
    }

    /// The original cannot return, so it stays in the hidden folder and the record stays too.
    func testFailedReturnKeepsTheRecord() async throws {
        let root = try makeRoot()
        try put("a", in: root)
        var calls = calls(in: root, .real)
        let swaps = OnceFlag()
        calls.swap = { swaps.claim() ? FileOperationEngine.swap($0, $1) : EIO }
        calls.trash = { _ in throw Injected() }
        do {
            try await run(.copy, ["a"], in: root, calls)
            XCTFail("The Trash failed")
        } catch {}
        let found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a"])
        XCTAssertEqual(found.map { text($0.url) }, ["original a"])
    }

    /// The move fails while the original is in the place of the source. If the items cannot be
    /// exchanged back, the original stays there and so does the record.
    func testMoveThatFailsAfterTheExchangeKeepsTheRecordOnlyIfTheOriginalDidNotReturn() async throws {
        for returns in [true, false] {
            let root = try makeRoot()
            try put("a", in: root)
            let before = try state(root)
            var calls = calls(in: root, .real)
            let swaps = OnceFlag()
            calls.swap = { swaps.claim() || returns ? FileOperationEngine.swap($0, $1) : EIO }
            do {
                try await run(.move, ["a"], in: root, calls, fault: { step, _, _ in
                    if step == "exchangePublished" { throw Injected() }
                })
                XCTFail("The move failed")
            } catch {}
            XCTAssertEqual(try records(root).count, returns ? 0 : 1, "returns: \(returns)")
            if returns { XCTAssertEqual(try state(root), before) }
            let found = await ReplacedOriginals.scan(directory: journals(root))
            XCTAssertEqual(found.map(\.name), returns ? [] : ["a"])
            XCTAssertEqual(found.map { physicalPath($0.url) },
                           returns ? [] : [physicalPath(root.appendingPathComponent("source/a"))])
            XCTAssertEqual(found.map { text($0.url) }, returns ? [] : ["original a"])
        }
    }

    /// The hidden folder holds the original under the name of the source.
    func testCopyAsReportsTheNameOfTheReplacedItem() async throws {
        let root = try makeRoot()
        try put("a", in: root)
        try Data("original other".utf8).write(to: root.appendingPathComponent("target/other"))
        var calls = calls(in: root, .real)
        let swaps = OnceFlag()
        calls.swap = { swaps.claim() ? FileOperationEngine.swap($0, $1) : EIO }
        calls.trash = { _ in throw Injected() }
        _ = try? await FileOperationEngine.copy(
            [root.appendingPathComponent("source/a")], to: root.appendingPathComponent("target"), quarantine: nil,
            progress: { _ in }, resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) },
            destinationName: "other", calls: calls)
        let found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["other"])
        XCTAssertEqual(found.map(\.url.lastPathComponent), ["a"])
        XCTAssertEqual(found.map { text($0.url) }, ["original other"])
    }

    func testOnlyReplaceUsesARecordAndUndoNever() async throws {
        for (operation, volume) in Self.modes {
            for choice in [nil, CopyConflictChoice.skip, .keepBoth] {
                let root = try makeRoot()
                try put("a", in: root)
                if choice == nil { try FileManager.default.removeItem(at: root.appendingPathComponent("target/a")) }
                try await run(operation, ["a"], in: root, calls(in: root, volume)) { _, _ in
                    CopyConflictDecision(choice: choice ?? .cancel)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: journals(root).path), "\(operation) \(volume)")
            }
            let root = try makeRoot()
            try put("a", in: root)
            let before = try contents(root)
            let history = OperationHistory()
            let operations = SafeFileOperations(history: history, calls: calls(in: root, volume))
            let source = [root.appendingPathComponent("source/a")], target = root.appendingPathComponent("target")
            let replace: CopyConflictResolver = { _, _ in CopyConflictDecision(choice: .replace) }
            if operation == .copy {
                try await operations.copyAsync(source, to: target, progress: { _ in }, resolveConflict: replace)
            } else {
                try await operations.moveAsync(source, to: target, progress: { _ in }, resolveConflict: replace)
            }
            try FileManager.default.removeItem(at: journals(root))
            try history.undo()
            XCTAssertEqual(try contents(root), before, "\(operation) \(volume)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: journals(root).path), "\(operation) \(volume): Undo")
        }
    }

    func testNothingIsReplacedWhenTheRecordCannotBeSaved() async throws {
        for (operation, volume) in Self.modes {
            let root = try makeRoot(), description = "\(operation) \(volume)"
            for name in ["a", "b"] { try put(name, in: root) }
            // The first item takes a free name, so the rollback must return it too.
            try FileManager.default.removeItem(at: root.appendingPathComponent("target/a"))
            // A file stands where the folder of the records should be.
            try Data().write(to: journals(root))
            let before = try state(root)
            do {
                try await run(operation, ["a", "b"], in: root, calls(in: root, volume))
                XCTFail("\(description): replaced without a record")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("target/b"), "\(description): \(error.localizedDescription)")
                XCTAssertNil((error as? LocalCopyExecutionFailure).flatMap { $0.disposition == .clean ? nil : $0 }, description)
            }
            XCTAssertEqual(try contents(root), try contents(root, from: before), description)
            XCTAssertEqual(try hiddenItems(root).count, 0, description)
            XCTAssertEqual(try state(root).keys.sorted(), before.keys.sorted(), "\(description): nothing is left behind")
        }
    }

    // MARK: Records

    func testRunningOperationOfThisProcessIsNotReported() async throws {
        let root = try makeRoot()
        let record = try leave(["a"], in: root, finishes: false)
        var found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found, [])
        XCTAssertEqual(try records(root).count, 1)
        record.finish()
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a"])
    }

    func testMissingOrDifferentTargetIsSilentAndKeepsTheRecord() async throws {
        let root = try makeRoot(), manager = FileManager.default
        try leave(["a"], in: root)
        let target = root.appendingPathComponent("target"), away = root.appendingPathComponent("away")
        try manager.moveItem(at: target, to: away)
        for step in ["missing", "different"] {
            let before = try state(root)
            let found = await ReplacedOriginals.scan(directory: journals(root))
            XCTAssertEqual(found, [], step)
            XCTAssertEqual(try state(root), before, step)
            XCTAssertEqual(try records(root).count, 1, step)
            if step == "missing" { try manager.createDirectory(at: target, withIntermediateDirectories: false) }
        }
        try manager.removeItem(at: target)
        try manager.moveItem(at: away, to: target)
        // The same folder on a volume with another UUID, for example a restored disk image.
        let record = try XCTUnwrap(try records(root).first), saved = try Data(contentsOf: record)
        try editHeader(of: record) { $0["volume"] = "00000000-0000-0000-0000-000000000000" }
        var found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found, [])
        XCTAssertEqual(try records(root).count, 1)
        // The volume is back.
        try saved.write(to: record)
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a"])
        // A volume without a UUID is recognized by the target folder.
        try editHeader(of: record) { $0["volume"] = nil }
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a"])
    }

    func testChangedOrMissingHiddenFolderIsNotReportedAndNothingIsTouched() async throws {
        let root = try makeRoot(), manager = FileManager.default
        try leave(["a", "b", "c", "d"], in: root)
        let hidden = try hiddenItems(root)
        // "a" is replaced by a foreign file, "b" is gone, and the folder of "c" is another one.
        let a = try XCTUnwrap(hidden["a"]), c = try XCTUnwrap(hidden["c"]).deletingLastPathComponent()
        try manager.moveItem(at: a, to: root.appendingPathComponent("taken"))
        try Data("foreign".utf8).write(to: a)
        try manager.removeItem(at: try XCTUnwrap(hidden["b"]).deletingLastPathComponent())
        try manager.moveItem(at: c, to: root.appendingPathComponent("moved"))
        try manager.createDirectory(at: c, withIntermediateDirectories: false)
        try Data("foreign".utf8).write(to: c.appendingPathComponent("c"))

        var before = try state(root)
        var found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["d"])
        XCTAssertEqual(try state(root), before)
        XCTAssertEqual(try records(root).count, 1, "Something is still reported")

        try manager.removeItem(at: try XCTUnwrap(hidden["d"]))
        before = try state(root)
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found, [])
        XCTAssertEqual(try state(root), before)
        XCTAssertEqual(try records(root), [], "Nothing is left to report")
    }

    func testDeadVolumeDoesNotHideOtherRecords() async throws {
        let dead = try makeRoot(), root = try makeRoot()
        try leave(["dead"], in: dead)
        try leave(["dead too"], in: dead)
        for record in try records(dead) {
            try editHeader(of: record) { $0["volume"] = "dead" }
            // It sorts first, so it is asked before the healthy one.
            try FileManager.default.createDirectory(at: journals(root), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: record, to: journals(root).appendingPathComponent("0" + record.lastPathComponent))
        }
        try leave(["a"], in: root)
        let answer = DispatchSemaphore(value: 0), asked = Counter()
        let deadPath = physicalPath(dead)
        let found = await ReplacedOriginals.scan(directory: journals(root), timeout: 0.3) { target in
            guard target.hasPrefix(deadPath) else { return }
            asked.add()
            answer.wait()
        }
        answer.signal()
        XCTAssertEqual(found.map(\.name), ["a"])
        XCTAssertEqual(asked.value, 1, "One dead volume is asked only once")
        XCTAssertEqual(try records(root).count, 3)
    }

    /// Otherwise Don't Show Again would delete the record together with originals nobody has seen.
    func testPartlySearchedRecordIsNotReportedAndIsKept() async throws {
        let root = try makeRoot(), names = (0..<25).map { "item \($0)" }
        try leave(names, in: root)
        let target = root.appendingPathComponent("target"), away = root.appendingPathComponent("away")
        for problem in ["does not answer", "disappears"] {
            let answer = DispatchSemaphore(value: 0), asked = Counter()
            let found = await ReplacedOriginals.scan(directory: journals(root), timeout: 0.5) { _ in
                asked.add()
                guard asked.value == 2 else { return }
                if problem == "disappears" { try? FileManager.default.moveItem(at: target, to: away) } else { answer.wait() }
            }
            answer.signal()
            XCTAssertEqual(asked.value, 2, problem)
            XCTAssertEqual(found.map(\.name), [], "The target \(problem) after the first group")
            XCTAssertEqual(try records(root).count, 1, problem)
            if problem == "disappears" { try FileManager.default.moveItem(at: away, to: target) }
            let all = await ReplacedOriginals.scan(directory: journals(root))
            XCTAssertEqual(all.map(\.name), names, "The next start after the target \(problem)")
        }
    }

    func testDamagedAndNewerRecordsAreSkippedAndKept() async throws {
        let root = try makeRoot()
        try leave(["a", "b"], in: root)
        let record = try XCTUnwrap(try records(root).first), saved = try Data(contentsOf: record)
        var found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a", "b"])
        // The end of the last line is missing.
        try saved.dropLast(5).write(to: record)
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["a"])

        var isNewer = saved
        isNewer.replaceSubrange(try XCTUnwrap(isNewer.range(of: Data("\"version\":1".utf8))), with: Data("\"version\":2".utf8))
        let contents = [Data(), Data("nonsense\n".utf8), isNewer]
        for (index, data) in contents.enumerated() {
            try data.write(to: record)
            found = await ReplacedOriginals.scan(directory: journals(root))
            XCTAssertEqual(found, [], "\(index)")
            XCTAssertEqual(try Data(contentsOf: record), data, "\(index)")
        }
        // One damaged line does not hide the others, and the record is not deleted without it.
        var lines = saved.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        lines[1] = Data("nonsense".utf8)
        try Data(lines.joined(separator: [UInt8(ascii: "\n")])).write(to: record)
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found.map(\.name), ["b"])
        for item in try hiddenItems(root).values { try FileManager.default.removeItem(at: item) }
        found = await ReplacedOriginals.scan(directory: journals(root))
        XCTAssertEqual(found, [])
        XCTAssertEqual(try records(root).count, 1)
    }

    // MARK: The sheet

    func testLaterKeepsEverythingAndForgetDeletesOnlyTheRecord() async throws {
        let root = try makeRoot()
        let names = (0..<45).map { "item \($0)\n" }
        try leave(names, in: root)
        let before = try state(root)
        for step in ["later", "forget"] {
            let model = try self.model(root)
            try await waitUntil("the sheet") { model.replacedOriginalsPresentation != nil }
            XCTAssertEqual(model.replacedOriginalsPresentation?.originals.map(\.name), names, step)
            XCTAssertEqual(try records(root).count, 1, step)
            if step == "later" { model.deferReplacedOriginals() } else { model.forgetReplacedOriginals() }
            XCTAssertNil(model.replacedOriginalsPresentation, step)
            XCTAssertNil(model.errorMessage, step)
            XCTAssertEqual(try state(root), before, step)
        }
        XCTAssertEqual(try records(root), [])
    }

    func testSheetWaitsForOtherSheets() async throws {
        let root = try makeRoot()
        try leave(["a"], in: root)
        var info = stat()
        XCTAssertEqual(lstat(root.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        let journal = FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: root, destinationRoot: root,
                                          stagingRoot: root.appendingPathComponent("stage"), stagingIdentity: identity,
                                          destinationIdentity: identity, phase: .active, operations: [])
        let model = try self.model(root)
        model.showSearchSheet = true
        try await waitUntil("the scans") { model.waitingReplacedOriginals != nil && !model.isCheckingMirrorRecovery }
        XCTAssertNil(model.replacedOriginalsPresentation, "Another sheet is open")
        model.mirrorRecoveryJournal = journal
        model.showSearchSheet = false
        XCTAssertFalse(model.canOfferReplacedOriginals, "The question about a mirror goes first")
        model.isCheckingMirrorRecovery = true
        model.mirrorRecoveryJournal = nil
        XCTAssertFalse(model.canOfferReplacedOriginals, "Another mirror can be found")
        model.isCheckingMirrorRecovery = false
        XCTAssertTrue(model.canOfferReplacedOriginals)
        model.offerReplacedOriginals()
        XCTAssertEqual(model.replacedOriginalsPresentation?.originals.map(\.name), ["a"])
        XCTAssertTrue(model.isExternalOpenHeldBySheet)
        XCTAssertFalse(model.canOfferReplacedOriginals)
        model.deferReplacedOriginals()
        XCTAssertFalse(model.canOfferReplacedOriginals, "Later means the next start")
    }

    // MARK: Fixtures

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderTests-\(UUID().uuidString)", isDirectory: true)
        for name in ["source", "target", "trash"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func put(_ name: String, in root: URL) throws {
        try Data("new \(name)".utf8).write(to: root.appendingPathComponent("source/\(name)"))
        try Data("original \(name)".utf8).write(to: root.appendingPathComponent("target/\(name)"))
    }

    private func journals(_ root: URL) -> URL { root.appendingPathComponent("journals", isDirectory: true) }

    private func records(_ root: URL) throws -> [URL] {
        let folder = journals(root)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try listedNames(atPath: folder.path).sorted().map { folder.appendingPathComponent($0) }
    }

    private func calls(in root: URL, _ volume: Volume) -> FileOperationCalls {
        var calls = FileOperationCalls()
        calls.mirrorJournalDirectory = journals(root)
        let trash = root.appendingPathComponent("trash")
        calls.trash = { item in
            let trashed = trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: item, to: trashed)
            return trashed
        }
        if volume == .noExchange { calls.swap = { _, _ in ENOTSUP } }
        if volume == .crossVolume {
            let source = physicalPath(root.appendingPathComponent("source"))
            let isInSource: @Sendable (Int32, String) -> Bool = { folder, name in
                (folder == AT_FDCWD ? physicalPath(URL(fileURLWithPath: name)) : openPath(folder)).hasPrefix(source)
            }
            calls.swap = {
                isInSource(AT_FDCWD, $0.path) != isInSource(AT_FDCWD, $1.path) ? EXDEV : FileOperationEngine.swap($0, $1)
            }
            calls.renameExclusively = {
                isInSource($0, $1) != isInSource($2, $3) ? EXDEV : FileOperationCalls().renameExclusively($0, $1, $2, $3)
            }
            calls.rename = {
                isInSource($0, $1) != isInSource($2, $3) ? EXDEV : FileOperationCalls().rename($0, $1, $2, $3)
            }
        }
        return calls
    }

    private func run(_ operation: Operation, _ names: [String], in root: URL, _ calls: FileOperationCalls,
                     fault: FileOperationFault? = nil,
                     resolve: @escaping CopyConflictResolver = { _, _ in CopyConflictDecision(choice: .replace) }) async throws {
        let sources = names.map { root.appendingPathComponent("source/\($0)") }, target = root.appendingPathComponent("target")
        switch operation {
        case .copy: _ = try await FileOperationEngine.copy(sources, to: target, quarantine: nil, progress: { _ in },
                                                           resolveConflict: resolve, calls: calls, fault: fault)
        case .move: _ = try await FileOperationEngine.move(sources, to: target, progress: { _ in },
                                                           resolveConflict: resolve, calls: calls, fault: fault)
        }
    }

    private func model(_ root: URL) throws -> AppModel {
        AppModel(previewService: InertPreviewService(), userDefaults: try isolatedTestDefaults().defaults,
                 fileOperationCalls: calls(in: root, .real))
    }

    /// Leaves the items in hidden folders with their record, as a killed batch does.
    @discardableResult
    private func leave(_ names: [String], in root: URL, finishes: Bool = true) throws -> ReplacedOriginalsRecord {
        let target = root.appendingPathComponent("target")
        let record = ReplacedOriginalsRecord(target: target, directory: journals(root))
        for name in names {
            let item = target.appendingPathComponent(name)
            try Data("original \(name)".utf8).write(to: item)
            let folder = target.appendingPathComponent(".range-commander-recovery-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try record.add(item, FileTreeSnapshot.capture(at: item), as: name, in: folder, .capture(at: folder))
            try FileManager.default.moveItem(at: item, to: folder.appendingPathComponent(name))
        }
        if finishes { record.finish() }
        return record
    }

    private func editHeader(of record: URL, _ edit: (inout [String: Any]) -> Void) throws {
        var lines = try Data(contentsOf: record).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var header = try XCTUnwrap(try JSONSerialization.jsonObject(with: lines[0]) as? [String: Any])
        edit(&header)
        lines[0] = try JSONSerialization.data(withJSONObject: header)
        try Data(lines.joined(separator: [UInt8(ascii: "\n")])).write(to: record)
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "missing" }

    /// The items in the hidden folders by their names there.
    private func hiddenItems(_ root: URL) throws -> [String: URL] {
        let target = root.appendingPathComponent("target")
        var result: [String: URL] = [:]
        for folder in try listedNames(atPath: target.path) where folder.hasPrefix(".range-commander-recovery-") {
            for name in try listedNames(atPath: target.path + "/" + folder) {
                XCTAssertNil(result[name])
                result[name] = target.appendingPathComponent(folder).appendingPathComponent(name)
            }
        }
        return result
    }

    /// Everything outside the folder of the records, with contents and inodes.
    private func state(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where !path.hasPrefix("journals/") {
            var info = stat()
            guard lstat(root.path + "/" + path, &info) == 0 else { throw POSIXError(.EIO) }
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            result[path] = (isFolder ? "folder" : text(root.appendingPathComponent(path))) + " \(info.st_ino)"
        }
        result["journals"] = nil
        return result
    }

    /// The contents of the source and the target. A returned item can have a new inode.
    private func contents(_ root: URL, from state: [String: String]? = nil) throws -> [String: String] {
        try (state ?? self.state(root)).filter { $0.key.hasPrefix("source") || $0.key.hasPrefix("target") }
            .mapValues { $0.components(separatedBy: " ").dropLast().joined(separator: " ") }
    }

    // MARK: The child process

    /// Tells the parent that this place was reached, and waits to be killed.
    private nonisolated static func stopHere(_ root: URL) -> Never {
        FileManager.default.createFile(atPath: root.path + "/ready", contents: nil)
        while true { pause() }
    }

    /// Runs `child` in another test process and kills it with SIGKILL where it calls `stopHere`.
    private func killChild(prepare: (URL) throws -> Void, child body: (URL) async throws -> Void,
                           whileRunning: (URL) async throws -> Void = { _ in },
                           afterwards: (URL) async throws -> Void) async throws {
        if let root = ProcessInfo.processInfo.environment[Self.childVariable] {
            // Ends the child even if the parent is killed first.
            alarm(60)
            return try await body(URL(fileURLWithPath: root, isDirectory: true))
        }
        let root = try makeRoot()
        try prepare(root)
        let method = try XCTUnwrap(name.split(separator: " ").last?.dropLast())
        let runner = CommandLine.arguments[0], isDirect = (runner as NSString).lastPathComponent == "xctest"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: isDirect ? runner : "/usr/bin/xcrun")
        child.arguments = (isDirect ? [] : ["xctest"])
            + ["-XCTest", "\(String(reflecting: type(of: self)))/\(method)", Bundle(for: type(of: self)).bundlePath]
        child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") }
            .merging([Self.childVariable: root.path]) { $1 }
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        let ready = root.appendingPathComponent("ready").path
        try await waitUntil("the child to stop before the Trash", timeout: 40) {
            FileManager.default.fileExists(atPath: ready) || !child.isRunning
        }
        XCTAssertTrue(child.isRunning, "The child ended before it was killed")
        try FileManager.default.removeItem(atPath: ready)
        try await whileRunning(root)
        XCTAssertEqual(kill(child.processIdentifier, SIGKILL), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
        try await afterwards(root)
    }
}

private func openPath(_ descriptor: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    return fcntl(descriptor, F_GETPATH, &buffer) == 0 ? String(cString: buffer) : ""
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}
