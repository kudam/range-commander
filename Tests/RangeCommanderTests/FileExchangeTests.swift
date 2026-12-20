import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Replace, its rollback and Undo without an atomic exchange. With a swap that returns ENOTSUP,
/// APFS takes the same path as HFS+. Nothing here can reach the real Trash, see `ExchangeFixture`.
@MainActor
final class FileExchangeTests: XCTestCase {
    private let unsupported: @Sendable (URL, URL) -> Int32 = { _, _ in ENOTSUP }

    func testReplaceAndUndoWithoutSwap() async throws {
        let kinds = ExchangeItem.allCases
        for (old, new) in kinds.map({ ($0, $0) }) + zip(kinds, kinds.dropFirst()) {
            try await verifyReplaceAndUndo(in: try base(), old, new, names: ["item"], swap: unsupported)
        }
    }

    func testNameKeepsItsLetterCase() async throws {
        try await verifyLetterCase(in: try base(), swap: unsupported)
    }

    func testOtherSwapErrorsNeverUseTheFallback() async throws {
        for code in [EIO, EXDEV, EACCES, EPERM, ENOENT, EINVAL] {
            for failsInUndo in [false, true] {
                let f = try ExchangeFixture(in: base(), .file, .file)
                let before = try FileObjectIdentity.capture(at: f.item)
                let events = EventLog(), history = OperationHistory(), undoing = OnceFlag()
                let failure = try await f.replace(history: history, swap: { first, second in
                    !failsInUndo || undoing.isClaimed ? code : FileOperationEngine.swap(first, second)
                }, fault: { events.record($0, $1, $2) })
                if failsInUndo {
                    XCTAssertNil(failure)
                    _ = undoing.claim()
                    let new = try FileObjectIdentity.capture(at: f.item)
                    XCTAssertThrowsError(try history.undo())
                    XCTAssertTrue(new.matches(at: f.item))
                    XCTAssertTrue(before.matches(at: f.trash.appendingPathComponent("item")))
                    XCTAssertEqual(events.names, ["afterCopyData", "stagingPrepared", "exchangePublished"], "\(code)")
                } else {
                    XCTAssertEqual(failure?.disposition, .clean)
                    XCTAssertEqual(failure?.message, FileManagerError.writeFailed(f.item, code).localizedDescription)
                    XCTAssertTrue(before.matches(at: f.item), "The original moved after \(code)")
                    XCTAssertEqual(events.names, ["afterCopyData", "stagingPrepared"], "\(code)")
                }
                XCTAssertEqual(f.hidden, [])
            }
        }
    }

    func testCancellationAndErrorsReturnTheOriginal() async throws {
        for kind in [ExchangeItem.file, .emptyFile, .folder] {
            for event in ["originalSetAside", "publishStarting", "publishPlaced"] {
                try await verifyInterruption(in: try base(), kind, at: event, swap: unsupported)
            }
        }
    }

    func testForeignItemIsNeverReplacedAndTheOriginalIsReported() async throws {
        for kind in [ExchangeItem.file, .folder] {
            for event in ["originalSetAside", "publishStarting", "publishPlaced", "returnStarting"] {
                // A file cannot be renamed over the published folder.
                for foreign in ForeignFile.allCases where kind == .file || event != "publishPlaced" || foreign == .created {
                    try await verifyForeign(foreign, in: try base(), kind, at: event, swap: unsupported)
                }
            }
        }
        try await verifyForeignDuringUndo(in: try base(), swap: unsupported)
    }

    /// The last check passed, but the item changed before it was set aside.
    func testItemThatChangedBeforeItWasSetAsideIsReturned() async throws {
        let f = try ExchangeFixture(in: base(), .file, .file)
        let item = f.item, root = f.root
        let failure = try await f.replace(swap: { _, _ in
            ForeignFile.renamed.put(at: item, root: root)
            return ENOTSUP
        })
        XCTAssertEqual(failure?.message, FileManagerError.itemChangedSinceOperation(item).localizedDescription)
        XCTAssertEqual(failure?.disposition, .clean)
        XCTAssertEqual(contents(item), foreignContents)
        XCTAssertEqual(f.hidden, [])
    }

    func testTrashFailureReturnsEveryOriginal() async throws {
        for trashed in [0, 1] { try await verifyTrashFailure(in: try base(), after: trashed, swap: unsupported) }
    }

    /// The path must reach the user even if the cause was a cancellation.
    func testItemLeftBehindIsNeverSafeToQuit() throws {
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let path = URL(fileURLWithPath: "/tmp/left-behind")
        for disposition in [LocalCopyFailureDisposition.partialUncertain, .rollbackFailed] {
            model.quitFailures = []
            let failure = LocalCopyExecutionFailure(CancellationError(), disposition: disposition, affectedPaths: [path])
            model.recordQuitFailure(failure)
            XCTAssertEqual(model.quitFailures?.count, 1)
            XCTAssertTrue(model.quitFailures?.first?.contains(path.path) == true)
            XCTAssertEqual(CompletedTransferOutcome.resolve(error: failure, isCancelling: true), .failed)
        }
        model.quitFailures = nil
    }

    func testCancelledFTPManagerDownloadStillShowsTheFileLeftBehind() async throws {
        let defaults = try isolatedTestDefaults().defaults
        let path = URL(fileURLWithPath: "/tmp/left-behind")
        let model = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: defaults), preferencesStore: FTPManagerPreferencesStore(defaults: defaults),
            credentialStore: FakeFTPProfileCredentialStore(),
            serviceFactory: { FTPConnectionService(options: $0, backend: LeftoverBackend(path: path)) })
        model.draft.name = "Test"
        model.draft.host = "ftp.example.test"
        model.draft.username = "user"
        model.draft.password = "secret"
        model.connect()
        for _ in 0..<500 where !model.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        model.selectedEntryID = model.listing.first?.id
        model.downloadSelected(to: path.deletingLastPathComponent()) {}
        XCTAssertTrue(model.isDownloading)
        model.disconnect()
        for _ in 0..<500 where model.isConnected || model.incompleteDownloadMessage == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.incompleteDownloadMessage?.contains(path.path) == true, model.incompleteDownloadMessage ?? "lost")
    }

    private func base() throws -> URL {
        let base = fixtureParent.appendingPathComponent("RCExchange-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(base) }
        return base
    }
}

/// Opt-in and local only, see `DiskImageTestCase`. The real swap, rename and link calls fail here.
@MainActor
final class DiskImageExchangeTests: DiskImageTestCase {
    private let fat = ["exfat", "fat32"]

    /// Runs in a new folder on the volume and then empties the volume. With a limit, it runs in a killable process.
    private func onVolume(_ name: String, limit: TimeInterval? = nil, _ body: (URL) async throws -> Void) async throws {
        let mount = try mountPoint(name), base = mount.appendingPathComponent("RCCopyFailure")
        func run() async throws {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            try await body(base)
        }
        if !isKillableChild { try resetVolume(mount) }
        if let limit { try await inKillableProcess(name, limit: limit) { try await run() } } else { try await run() }
        if !isKillableChild { try resetVolume(mount) }
    }

    func testReplaceAndUndoOnEveryVolume() async throws {
        for volume in ["hfs"] + fat {
            let kinds = ExchangeItem.allCases.filter { volume == "hfs" || $0 != .link }
            for (old, new) in kinds.map({ ($0, $0) }) + zip(kinds, kinds.dropFirst()) {
                try await onVolume(volume) { try await verifyReplaceAndUndo(in: $0, old, new, names: ["item"]) }
            }
            // The original can have a name in either Unicode form.
            let name = "žluťoučký kůň"
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                try await onVolume(volume) {
                    try await verifyReplaceAndUndo(in: $0, kind, kind, names: [name.precomposedStringWithCanonicalMapping,
                                                                               name.decomposedStringWithCanonicalMapping])
                }
            }
        }
    }

    func testNameKeepsItsLetterCaseOnEveryVolume() async throws {
        for volume in ["hfs"] + fat { try await onVolume(volume) { try await verifyLetterCase(in: $0) } }
    }

    func testCancellationAndErrorsReturnTheOriginalOnEveryVolume() async throws {
        for (volume, kinds) in [("hfs", [ExchangeItem.file]), ("exfat", [.file, .folder]), ("fat32", [.emptyFile, .folder])] {
            for kind in kinds {
                for event in ["originalSetAside", "publishStarting", "publishCopying", "publishPlaced"]
                where (volume != "hfs" && kind != .emptyFile) || event != "publishCopying" {
                    try await onVolume(volume) { try await verifyInterruption(in: $0, kind, at: event) }
                }
            }
        }
    }

    func testForeignItemIsNeverReplacedOnEveryVolume() async throws {
        for (volume, kind) in [("hfs", ExchangeItem.file), ("exfat", .file), ("fat32", .file), ("exfat", .folder)] {
            for event in ["originalSetAside", "publishStarting", "publishCopying", "publishPlaced",
                          "returnStarting", "returnCopying", "returnPlaced"] {
                if volume == "hfs", event.hasSuffix("Copying") || event == "returnPlaced" { continue }
                if kind == .folder, event.hasSuffix("Placed") { continue }
                for foreign in ForeignFile.allCases where kind == .file || foreign == .created || !event.hasSuffix("Copying") {
                    try await onVolume(volume) { try await verifyForeign(foreign, in: $0, kind, at: event) }
                }
            }
            try await onVolume(volume) { try await verifyForeignDuringUndo(in: $0) }
        }
    }

    func testTrashFailureReturnsEveryOriginalOnExFATAndFAT() async throws {
        for volume in fat {
            for trashed in [0, 1] { try await onVolume(volume) { try await verifyTrashFailure(in: $0, after: trashed) } }
        }
    }

    /// The volume gives an empty file a new inode when the Trash renames it (#177). Undo still
    /// returns it, but never another empty file in its place.
    func testTrashOfAnEmptyFileAndItsUndoOnExFATAndFAT() async throws {
        for volume in fat {
            for replacesEmptyFile in [false, true] {
                try await onVolume(volume) { base in
                    let folder = base.appendingPathComponent("folder"), trash = base.appendingPathComponent("test-trash")
                    for url in [folder, trash] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
                    let empty = folder.appendingPathComponent("empty.txt"), full = folder.appendingPathComponent("full.txt")
                    try Data().write(to: empty)
                    try Data("full".utf8).write(to: full)
                    // The test's own Trash on the same volume, never the real one.
                    let places = TrashPlaces()
                    let history = OperationHistory()
                    let operations = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { item in
                        let place = trash.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
                        let trashed = place.appendingPathComponent(item.lastPathComponent)
                        try FileManager.default.moveItem(at: item, to: trashed)
                        places.record(item.lastPathComponent, trashed)
                        return trashed
                    }))
                    let scenario = "\(volume) replaced: \(replacesEmptyFile)"

                    try await operations.trashAsync([empty, full], progress: { _ in })
                    let trashedEmpty = try XCTUnwrap(places.url(for: "empty.txt"), scenario)
                    let trashedFull = try XCTUnwrap(places.url(for: "full.txt"), scenario)
                    XCTAssertEqual(visibleNames(folder), [], scenario)
                    XCTAssertEqual(history.nextDescription, L10n.string("undo.trashItems", 2), scenario)

                    if replacesEmptyFile {
                        // Another empty file of the same name lands at the same place in the Trash.
                        let identity = try FileObjectIdentity.capture(at: trashedEmpty)
                        try FileManager.default.removeItem(at: trashedEmpty)
                        try await Task.sleep(for: .milliseconds(1_100))
                        try Data().write(to: trashedEmpty)
                        try XCTSkipIf(identity.matches(at: trashedEmpty), "The volume reused the identity: \(scenario)")
                        XCTAssertThrowsError(try history.undo(), scenario) { error in
                            XCTAssertEqual(error.localizedDescription,
                                           FileManagerError.itemChangedSinceOperation(trashedEmpty).localizedDescription, scenario)
                        }
                        XCTAssertEqual(contents(trashedEmpty), contentsDescription(Data()), scenario)
                        XCTAssertEqual(contents(trashedFull), contentsDescription(Data("full".utf8)), scenario)
                        XCTAssertEqual(visibleNames(folder), [], "Nothing moves back: \(scenario)")
                        XCTAssertTrue(history.canUndo, scenario)
                    } else {
                        try history.undo()
                        XCTAssertEqual(contents(empty), contentsDescription(Data()), scenario)
                        XCTAssertEqual(contents(full), contentsDescription(Data("full".utf8)), scenario)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: trashedEmpty.path), scenario)
                        XCTAssertFalse(FileManager.default.fileExists(atPath: trashedFull.path), scenario)
                    }
                }
            }
        }
    }

    /// Neither a cancelled task nor a pause may stop the return of an original.
    func testReturnIgnoresCancellationAndPause() async throws {
        for volume in fat {
            try await onVolume(volume, limit: 30) { base in
                for cancels in [true, false] {
                    let f = try ExchangeFixture(in: base.appendingPathComponent("\(cancels)"), .large, .file)
                    let original = contents(f.item), control = LocalTransferControl(), returning = EventLog()
                    let failure = try await LocalTransferControl.$current.withValue(control) {
                        try await f.replace(fault: { event, first, second in
                            if event == "publishStarting" { throw Injected() }
                            guard event == "returnStarting" || event == "returnCopying" else { return }
                            returning.record(event, first, second)
                            if cancels { withUnsafeCurrentTask { $0?.cancel() } } else { control.pause() }
                        })
                    }
                    XCTAssertGreaterThan(returning.names.count, 2)
                    XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "")
                    XCTAssertEqual(contents(f.item), original, volume)
                    XCTAssertEqual(f.hidden, [])
                }
                let f = try ExchangeFixture(in: base.appendingPathComponent("undo"), .large, .file)
                let original = contents(f.item), history = OperationHistory()
                let failure = try await f.replace(history: history, fault: { event, _, _ in
                    if event == "returnStarting" { withUnsafeCurrentTask { $0?.cancel() } }
                })
                XCTAssertNil(failure, failure?.localizedDescription ?? "")
                let error = await taskError(Task { @MainActor in try history.undo() })
                XCTAssertTrue(error is CancellationError, "Cancelled only after the item: \(String(describing: error))")
                XCTAssertEqual(contents(f.item), original, volume)
                XCTAssertEqual(f.hidden + visibleNames(f.trash), [])
            }
        }
    }

    /// The cleanup after a finished copy can fail too. The original is still returned.
    func testForeignFileInAHiddenFolderIsKeptAndReported() async throws {
        for volume in fat {
            for point in ["publishPlaced", "returnPlaced"] {
                try await onVolume(volume) { base in
                    let f = try ExchangeFixture(in: base, .file, .file)
                    let original = contents(f.item), root = f.root
                    let failure = try await f.replace(fault: { event, hidden, _ in
                        if point == "returnPlaced", event == "publishStarting" { throw Injected() }
                        if event == point { ForeignFile.renamed.put(at: hidden, root: root) }
                    })
                    XCTAssertEqual(failure?.disposition, .partialUncertain, failure?.localizedDescription ?? "no error")
                    XCTAssertEqual(failure?.affectedPaths.map(contents), [foreignContents], "\(volume) \(point)")
                    XCTAssertEqual(contents(f.item), original, "\(volume) \(point)")
                }
            }
            // If only the restored original cannot be removed from the Trash, Undo is complete.
            try await onVolume(volume) { base in
                let f = try ExchangeFixture(in: base, .file, .file)
                let original = contents(f.item), trashed = f.trash.appendingPathComponent("item"), root = f.root
                let history = OperationHistory()
                let failure = try await f.replace(history: history, fault: { event, _, _ in
                    if event == "returnPlaced" { ForeignFile.renamed.put(at: trashed, root: root) }
                })
                XCTAssertNil(failure, failure?.localizedDescription ?? "")
                XCTAssertNoThrow(try history.undo(), volume)
                XCTAssertEqual(contents(f.item), original, volume)
                XCTAssertEqual(contents(trashed), foreignContents, volume)
                XCTAssertEqual(f.hidden, [])
            }
            // Another app saved a file in the new folder before the prepared one was renamed over it.
            try await onVolume(volume) { base in
                let f = try ExchangeFixture(in: base, .folder, .folder)
                let original = contents(f.item), saved = f.item.appendingPathComponent("saved"), root = f.root
                let failure = try await f.replace(fault: { event, _, _ in
                    if event == "publishCopying" { ForeignFile.created.put(at: saved, root: root) }
                })
                XCTAssertEqual(contents(saved), foreignContents, volume)
                assertReported(failure, original, "\(volume): \(failure?.localizedDescription ?? "no error")")
            }
        }
    }

    func testMissingSpaceLeavesTheOriginalInPlace() async throws {
        for volume in fat {
            try await onVolume(volume) { base in
                let f = try ExchangeFixture(in: base, .file, .file)
                let free = try freeSpace(base)
                // The prepared copy fits, but the published one would not. The disk never gets full.
                f.source = try temporarySource()
                try randomData(free * 6 / 10).write(to: f.source.appendingPathComponent("item"))
                let before = try FileObjectIdentity.capture(at: f.item), events = EventLog()
                let failure = try await f.replace(fault: { events.record($0, $1, $2) })
                XCTAssertEqual(failure?.message, FileManagerError.writeFailed(f.item, ENOSPC).localizedDescription)
                XCTAssertEqual(failure?.disposition, .clean)
                XCTAssertTrue(before.matches(at: f.item), "The original moved")
                XCTAssertEqual(events.names, ["afterCopyData", "stagingPrepared"])
                XCTAssertEqual(f.hidden, [])
            }
            try await onVolume(volume) { base in
                let f = try ExchangeFixture(in: base, .large, .file)
                let original = contents(f.item), replacement = contents(f.newItem), history = OperationHistory()
                let failure = try await f.replace(history: history)
                XCTAssertNil(failure, failure?.localizedDescription ?? "")
                // The original is 3 MB.
                try Data(count: freeSpace(base) - 3 * 1_024 * 1_024).write(to: f.root.appendingPathComponent("filler"))
                XCTAssertThrowsError(try history.undo()) { error in
                    XCTAssertEqual(error.localizedDescription, FileManagerError.writeFailed(f.item, ENOSPC).localizedDescription)
                }
                XCTAssertEqual(contents(f.item), replacement, volume)
                XCTAssertEqual(contents(f.trash.appendingPathComponent("item")), original, volume)
                XCTAssertEqual(f.hidden, [])
            }
        }
    }

    /// Another app uses the space after the check. exFAT needs its own image, because it keeps
    /// wrong free space after the disk was full.
    func testDiskThatFillsDuringPublicationReturnsTheOriginal() async throws {
        for volume in ["exfat12", "fat32"] {
            try await onVolume(volume, limit: 60) { base in
                let f = try ExchangeFixture(in: base, .large, .large)
                let original = contents(f.item), filler = f.root.appendingPathComponent("filler")
                let failure = try await f.replace(fault: { event, _, _ in
                    if event == "publishStarting" { fillDisk(filler) }
                })
                XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "replaced on a full disk")
                XCTAssertTrue(failure?.message.contains(String(cString: strerror(ENOSPC))) == true, failure?.message ?? "")
                XCTAssertEqual(contents(f.item), original, volume)
                XCTAssertEqual(f.hidden, [])
            }
        }
    }

    /// The first file of a batch is already replaced when the second one does not fit.
    func testFullDiskDuringABatchReturnsTheFirstOriginal() async throws {
        for volume in ["exfat13", "fat32"] {
            try await onVolume(volume, limit: 60) { base in
                let f = try ExchangeFixture(in: base, .large, .large)
                f.source = try temporarySource()
                try ExchangeItem.file.create(at: f.source.path + "/item", "replacement")
                try randomData(freeSpace(base) + 1_024 * 1_024).write(to: f.source.appendingPathComponent("second"))
                try ExchangeItem.file.create(at: f.target.path + "/second", "second")
                let items = ["item", "second"].map { f.target.appendingPathComponent($0) }
                let originals = items.map(contents)
                let failure = try await f.replace(["item", "second"])
                XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "replaced on a full disk")
                XCTAssertTrue(failure?.message.contains(String(cString: strerror(ENOSPC))) == true, failure?.message ?? "")
                XCTAssertEqual(items.map(contents), originals, volume)
                XCTAssertEqual(f.hidden, [])
            }
        }
    }

    func testOrdinaryAttributeNameAndLinksAreRefusedUnchanged() async throws {
        for volume in fat {
            for (old, new) in [(ExchangeItem.file, ExchangeItem.file), (.link, .file), (.file, .link)] {
                try await onVolume(volume) { base in
                    let f = try ExchangeFixture(in: base, old, new)
                    let attributes = f.target.appendingPathComponent("._item")
                    let hasLink = old == .link || new == .link
                    if !hasLink { try Data("my notes".utf8).write(to: attributes) }
                    let original = contents(f.item), events = EventLog()
                    let failure = try await f.replace(fault: { events.record($0, $1, $2) })
                    XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "no error")
                    XCTAssertEqual(failure?.message, hasLink
                        ? FileManagerError.moveFailed(f.item, ENOTSUP).localizedDescription
                        : FileManagerError.destinationExists(attributes).localizedDescription)
                    XCTAssertEqual(contents(f.item), original)
                    if !hasLink { XCTAssertEqual(try Data(contentsOf: attributes), Data("my notes".utf8)) }
                    XCTAssertEqual(events.names, ["afterCopyData", "stagingPrepared"])
                    XCTAssertEqual(f.hidden, [])
                }
            }
        }
    }

    // MARK: Downloads

    func testDownloadsFinishOnExFATAndFAT() async throws {
        for volume in fat {
            for download in Download.allCases {
                for (index, size) in [0, 300_000].enumerated() {
                    try await onVolume(volume) { base in
                        let destination = base.appendingPathComponent("stažený-\(index)")
                        let payload = randomData(size)
                        try await download.run(payload, to: destination)
                        XCTAssertEqual(try Data(contentsOf: destination), payload, "\(volume) \(download)")
                        XCTAssertEqual(visibleNames(base).count, 1, "\(volume) \(download) left \(visibleNames(base))")
                    }
                }
            }
        }
    }

    func testDownloadsNeverReplaceAForeignFile() async throws {
        for (volume, download) in [("exfat", Download.sftp), ("exfat", .ftp), ("fat32", .sftp), ("fat32", .ftp)] {
            for event in ["publishStarting", "publishCopying", "publishPlaced"] {
                for (foreign, cancels) in [(ForeignFile.created, false), (.renamed, false), (.renamed, true)] {
                    try await onVolume(volume) { base in
                        let destination = base.appendingPathComponent("file"), relay = TaskCancellationRelay(), once = OnceFlag()
                        let description = "\(volume) \(download) \(event) \(foreign) \(cancels)"
                        let task = Task {
                            try await download.run(randomData(300_000), to: destination) { name, _, _ in
                                guard name == event, once.claim() else { return }
                                foreign.put(at: destination, root: base)
                                if cancels { relay.cancel() }
                            }
                        }
                        relay.install(task)
                        let error = await taskError(task)
                        XCTAssertTrue(once.isClaimed, "\(description): \(String(describing: error))")
                        XCTAssertEqual(contents(destination), foreignContents, description)
                        XCTAssertEqual(visibleNames(base), ["file"], description)
                        if event == "publishStarting" {
                            if cancels { return XCTAssertNotNil(error, description) }
                            switch download {
                            case .sftp: XCTAssertEqual(error as? SFTPConnectionError, .destinationAlreadyExists, description)
                            case .ftp: XCTAssertEqual(collision(error), destination.standardizedFileURL, description)
                            }
                        } else {
                            let failure = error as? LocalCopyExecutionFailure
                            XCTAssertEqual(failure?.disposition, .partialUncertain, "\(description): \(String(describing: error))")
                            XCTAssertEqual(failure?.affectedPaths, [destination.standardizedFileURL], description)
                            XCTAssertEqual(failure?.wasCancellation, false, description)
                        }
                    }
                }
            }
        }
    }

    func testDownloadCleansUpOnlyItsOwnFiles() async throws {
        for (volume, download) in [("exfat", Download.ftp), ("fat32", .sftp)] {
            try await onVolume(volume) { base in
                let destination = base.appendingPathComponent("file"), relay = TaskCancellationRelay()
                let task = Task {
                    try await download.run(randomData(300_000), to: destination) { name, _, _ in
                        if name == "publishCopying" { relay.cancel() }
                    }
                }
                relay.install(task)
                let error = await taskError(task)
                XCTAssertTrue(error is CancellationError || (error as? FTPConnectionError) == .cancelled,
                              "\(download): \(String(describing: error))")
                XCTAssertEqual(visibleNames(base), [], "\(download)")

                // The hidden file is replaced by another app just before it is removed.
                try await download.run(Data("payload".utf8), to: destination) { name, _, _ in
                    guard name == "publishPlaced", let hidden = visibleNames(base).first(where: { $0.hasPrefix(".Range") })
                    else { return }
                    ForeignFile.renamed.put(at: base.appendingPathComponent(hidden), root: base)
                }
                XCTAssertEqual(try Data(contentsOf: destination), Data("payload".utf8))
                let foreign = visibleNames(base).filter { $0 != "file" }
                XCTAssertEqual(foreign.map { contents(base.appendingPathComponent($0)) }, [foreignContents], "\(download)")
            }
            try await onVolume(volume) { base in
                let attributes = base.appendingPathComponent("._file")
                try Data("my notes".utf8).write(to: attributes)
                let task = Task { try await download.run(Data("payload".utf8), to: base.appendingPathComponent("file")) }
                let error = await taskError(task)
                XCTAssertTrue(error as? SFTPConnectionError == .destinationAlreadyExists
                    || collision(error) == attributes.standardizedFileURL, "\(String(describing: error))")
                XCTAssertEqual(try Data(contentsOf: attributes), Data("my notes".utf8))
                XCTAssertEqual(contents(base.appendingPathComponent("file")), "missing")
            }
        }
    }

    /// exFAT removes an item only by the Unicode form that created its name.
    func testPanelDownloadOfAccentedNamesLeavesNoHiddenFolder() async throws {
        for volume in fat {
            for form in [\String.precomposedStringWithCanonicalMapping, \.decomposedStringWithCanonicalMapping] {
                try await onVolume(volume) { base in
                    let f = try ExchangeFixture(in: base, .file, .file)
                    let names = ["složka"[keyPath: form], "žluťoučký.txt"[keyPath: form]]
                    let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: 22)
                    let request = RemoteCopyRequest(
                        service: AccentedService(folder: names[0], file: names[1]), uploading: false,
                        paths: [URL(fileURLWithPath: "/" + names[0])], target: f.target, location: location,
                        localIdentities: [try FileObjectIdentity.capture(at: f.target)], sourceTabID: UUID(), destinationTabID: UUID())
                    let history = OperationHistory()
                    let results = try await RemoteTransferEngine(service: request.service).copy(
                        request, runner: f.operations(history), progress: { _ in }, conflict: { _ in .init(choice: .cancel) })
                    XCTAssertEqual(results.map(\.outcome), [.copied])
                    let file = f.target.appendingPathComponent(names[0]).appendingPathComponent(names[1])
                    XCTAssertEqual(try Data(contentsOf: file), Data("remote".utf8))
                    XCTAssertEqual(f.hidden, [], volume)
                    try history.undo()
                }
            }
        }
    }

    // MARK: Moving an empty file

    func testEmptyFilesMoveAndUndo() async throws {
        for volume in fat {
            try await onVolume(volume) { base in
                let f = try ExchangeFixture(in: base, .file, .emptyFile)
                try FileManager.default.removeItem(at: f.item)
                let second = f.source.appendingPathComponent("second")
                try Data().write(to: second)
                let sources = [f.newItem, second], history = OperationHistory()
                let identities = try sources.map { try FileObjectIdentity.capture(at: $0) }
                let target = try FileObjectIdentity.capture(at: f.target)
                // An error at the second item has to return the first one, which has a new inode.
                let error = await taskError(Task {
                    _ = try await FileOperationEngine.move(
                        sources, to: f.target, progress: { _ in }, expectedSourceIdentities: identities,
                        expectedTargetIdentity: target,
                        fault: { event, source, _ in if event == "beforeMove", source.lastPathComponent == "second" { throw Injected() } })
                })
                XCTAssertTrue(error is Injected, "\(volume): \(String(describing: error))")
                XCTAssertEqual(visibleNames(f.source), ["item", "second"])
                XCTAssertEqual(visibleNames(f.target), [])

                try await f.operations(history).moveAsync(
                    sources, to: f.target, expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
                    expectedTargetIdentity: target, progress: { _ in })
                XCTAssertEqual(visibleNames(f.source), [], volume)
                XCTAssertEqual(visibleNames(f.target), ["item", "second"], volume)
                try history.undo()
                XCTAssertEqual(visibleNames(f.source), ["item", "second"], volume)
                XCTAssertEqual(visibleNames(f.target), [], volume)
            }
        }
    }

    /// Another empty file with the same birth time must not pass for the moved one.
    func testEmptyFileMoveRejectsAnotherEmptyFile() async throws {
        let birth = Date(timeIntervalSince1970: 1_700_000_000), mark = Date(timeIntervalSince1970: 1_800_000_000)
        for volume in fat {
            for event in ["beforeMove", "afterMove"] {
                for foreign in ForeignFile.allCases {
                    try await onVolume(volume) { base in
                        let f = try ExchangeFixture(in: base, .file, .emptyFile)
                        try FileManager.default.removeItem(at: f.item)
                        try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: f.newItem.path)
                        let error = await taskError(Task {
                            _ = try await FileOperationEngine.move(
                                [f.newItem], to: f.target, progress: { _ in },
                                expectedSourceIdentities: [try FileObjectIdentity.capture(at: f.newItem)],
                                expectedTargetIdentity: try FileObjectIdentity.capture(at: f.target),
                                fault: { name, source, destination in
                                    guard name == event else { return }
                                    let replaced = event == "beforeMove" ? source : destination
                                    foreign.put(at: replaced, root: base, text: "")
                                    try FileManager.default.setAttributes([.creationDate: birth, .modificationDate: mark],
                                                                          ofItemAtPath: replaced.path)
                                })
                        })
                        if event == "afterMove" {
                            // #176: the rollback returns only the file that the rename moved. The foreign one
                            // stays in the target and both places are reported.
                            let description = "\(volume) \(event) \(foreign)"
                            guard let failure = error as? LocalCopyExecutionFailure else {
                                return XCTFail("\(description): \(String(describing: error))")
                            }
                            func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "/private/var/", with: "/var/") }
                            XCTAssertEqual(failure.disposition, .rollbackFailed, description)
                            XCTAssertEqual(Set(failure.affectedPaths.map(physicalPath)), Set([f.item, f.newItem].map(physicalPath)),
                                           description)
                            XCTAssertEqual(failure.uncertainPaths.map(physicalPath), [physicalPath(f.newItem)], description)
                            XCTAssertEqual(plain(failure.cause),
                                           plain(FileManagerError.itemChangedSinceOperation(f.item).localizedDescription), description)
                            let modified = try FileManager.default.attributesOfItem(atPath: f.item.path)[.modificationDate]
                            XCTAssertEqual(modified as? Date, mark, description)
                            XCTAssertEqual(visibleNames(f.target), [f.item.lastPathComponent], description)
                            XCTAssertFalse(visibleNames(f.source).contains(f.newItem.lastPathComponent), description)
                            return
                        }
                        guard case FileManagerError.itemChangedSinceOperation? = error else {
                            return XCTFail("\(volume) \(event) \(foreign): \(String(describing: error))")
                        }
                        // Before the rename, the foreign file took the place of the source. The rename moved it,
                        // so the rollback returns it to the source.
                        let modified = try FileManager.default.attributesOfItem(atPath: f.newItem.path)[.modificationDate]
                        XCTAssertEqual(modified as? Date, mark, "\(volume) \(event) \(foreign)")
                        XCTAssertEqual(visibleNames(f.target), [])
                    }
                }
            }
        }
    }

    // MARK: Moving to an occupied name

    private let likes: [(String, MoveMode)] = [("hfs", .noExchange), ("exfat", .copying), ("fat32", .copying)]

    func testMoveAndUndoOnEveryVolume() async throws {
        for (volume, like) in likes {
            for (old, new) in [(ExchangeItem.file, ExchangeItem.file), (.emptyFile, .emptyFile), (.folder, .folder),
                               (.folder, .file), (.file, .folder)] {
                try await onVolume(volume) { try await verifyMoveAndUndo(.replace, in: $0, .real, old, new, like: like) }
                guard old == new else { continue }
                try await onVolume(volume) { try await verifyMoveAndUndo(.keepBoth, in: $0, .real, old, new, like: like) }
            }
        }
    }

    func testMoveErrorsAndCancellationReturnBothItemsOnEveryVolume() async throws {
        for (volume, like) in likes {
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                for choice in [CopyConflictChoice.replace, .keepBoth] {
                    var points = ["beforeMove"]
                    if like == .copying { points += ["publishStarting", "publishPlaced"] }
                    for point in points {
                        try await onVolume(volume) {
                            try await verifyInterruptedMove(choice, in: $0, .real, kind, at: point, like: like)
                        }
                    }
                }
            }
        }
    }

    func testMoveNeverReplacesAForeignItemOnEveryVolume() async throws {
        for (volume, like) in likes {
            for foreign in [ForeignItem.file, .folder] {
                for kind in [ExchangeItem.file, .folder] {
                    try await onVolume(volume) {
                        try await verifyForeignBeforeReplace(foreign, in: $0, .real, kind, like: like)
                    }
                    for byUndo in [true, false] {
                        for place in ["source/item", "target/item"] {
                            try await onVolume(volume) {
                                try await verifyForeignDuringReturn(foreign, at: place, byUndo: byUndo, in: $0, .real, kind, like: like)
                            }
                        }
                    }
                }
            }
        }
    }

    func testMoveKeepsAttributesOnExFATAndFAT() async throws {
        for volume in fat {
            for choice in [CopyConflictChoice.replace, .keepBoth] {
                try await onVolume(volume) { try await verifyAttributes(choice, in: $0, .real, like: .copying) }
            }
        }
    }

    /// The disk never gets full: 3 MiB stay free, but the check needs 1 MiB more than the file has.
    func testMoveWithoutSpaceChangesNothingOnExFATAndFAT() async throws {
        for volume in fat {
            try await onVolume(volume) { base in
                let f = try MoveFixture(in: base, .real, like: .copying)
                for name in ["item", "other"] {
                    try f.put("source/" + name, .large, "moved")
                    try f.put("target/" + name, .file, name + " original")
                }
                try await f.move(["item"], .replace)
                let before = try f.state(), filler = f.root.appendingPathComponent("filler")
                try Data(count: freeSpace(base) - 3 * 1_024 * 1_024).write(to: filler)
                let free = try freeSpace(base)
                XCTAssertTrue((2 * 1_024 * 1_024 ..< 4 * 1_024 * 1_024).contains(free), "\(volume): \(free) bytes are free")

                let undoError = await f.error { try f.history.undo() }
                f.assertReported(undoError, ["target/item", "trash/item"],
                                 cause: FileManagerError.writeFailed(f.url("target/item"), ENOSPC), volume)
                try f.assertState(before, inodes: true, volume)
                f.hooks.reset()
                let error = await f.error { try await f.move(["other"], .replace) }
                XCTAssertEqual(text(error), text(FileManagerError.writeFailed(f.url("target/other"), ENOSPC)), volume)
                try f.assertState(before, inodes: true, volume)
                XCTAssertEqual(f.hooks.log, ["exchangeStarting 1", "swap 1", "rename 1"], volume)
            }
        }
    }

    /// FAT moves or removes an item only by the Unicode form that created its name.
    func testMoveKeepsTheExactNamesOnExFATAndFAT() async throws {
        let name = "žluťoučký kůň"
        let composed = name.precomposedStringWithCanonicalMapping, decomposed = name.decomposedStringWithCanonicalMapping
        func bytes(_ f: MoveFixture) throws -> [[[UInt8]]] {
            try ["source", "target", "trash"].map { try listedNames(atPath: f.url($0).path).filter { !$0.hasPrefix("._") }.map { Array($0.utf8) } }
        }
        for volume in fat {
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                for fails in [false, true] {
                    try await onVolume(volume) { base in
                        let f = try MoveFixture(in: base, .real, like: .copying), description = "\(volume) \(kind) \(fails)"
                        try f.put("source/" + decomposed, kind, "moved")
                        try f.put("target/" + composed, kind, "original")
                        try f.put("source/next", .file, "next")
                        let before = try f.state(), names = try bytes(f)
                        if fails {
                            f.hooks.event = { event, _, _ in if event == "beforeMove" { throw Injected() } }
                            let error = await f.error { try await f.move([decomposed, "next"], .replace) }
                            XCTAssertTrue(error is Injected, "\(description): \(text(error))")
                        } else {
                            let error = await f.error { try await f.move([decomposed], .replace) }
                            XCTAssertNil(error, "\(description): \(text(error))")
                            guard error == nil else { return }
                            XCTAssertEqual(try f.state().count, 3, description)
                            let undoError = await f.error { try f.history.undo() }
                            XCTAssertNil(undoError, "\(description): \(text(undoError))")
                        }
                        try f.assertState(before, description)
                        XCTAssertEqual(try bytes(f), names, description)
                    }
                }
                for choice in [CopyConflictChoice.replace, .keepBoth] {
                    try await onVolume(volume) { try await verifyComposedSource(choice, in: $0, .real, kind, like: .copying, volume: volume) }
                }
            }
        }
    }

    // MARK: Moving to another volume

    /// A source that cannot be removed stays as it is, and the target gets nothing, not even a "._" file.
    func testVolumeMoveLeavesNothingWhenASourceCannotBeRemoved() async throws {
        for volume in ["apfs", "case", "hfs"] + fat {
            try await inChild(on: volume) { base in
                for isLocked in [true, false] {
                    let description = "\(volume), \(isLocked ? "locked file" : "file in a nested 0555 folder")"
                    let move = try VolumeMove(from: temporarySource(), to: base.appendingPathComponent(isLocked ? "locked" : "nested"))
                    let protected = [move.item, move.target.appendingPathComponent("item")].map {
                        isLocked ? $0.path : $0.path + "/nested"
                    }
                    // Only the source of this test, and the copy that the move must not leave.
                    defer { protected.forEach(makeRemovable) }
                    if isLocked {
                        try ExchangeItem.file.create(at: protected[0], "moved")
                    } else {
                        try FileManager.default.createDirectory(atPath: protected[0], withIntermediateDirectories: true)
                        try ExchangeItem.file.create(at: protected[0] + "/file", "moved")
                    }
                    guard (isLocked ? lchflags(protected[0], UInt32(UF_IMMUTABLE)) : chmod(protected[0], 0o555)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    let error = try await move.run()
                    let reason = String(cString: strerror(isLocked ? EPERM : EACCES))
                    XCTAssertTrue(error?.localizedDescription.contains(reason) == true, "\(description): \(text(error))")
                    move.assertNothingChanged(description)
                }
            }
        }
    }

    /// The first report of some, but not all, bytes of the file cancels the move.
    func testVolumeMoveIsCancelledInsideAFile() async throws {
        let size = 6 * 1_024 * 1_024
        for volume in ["apfs", "exfat"] {
            try await inChild(on: volume) { base in
                let move = try VolumeMove(from: temporarySource(), to: base)
                try randomData(size).write(to: move.item)
                let steps = move.steps, relay = move.relay, cancelled = OnceFlag()
                let error = try await move.run { report in
                    _ = steps.next("report")
                    guard let bytes = report.completedBytes else { return }
                    _ = steps.next("bytes")
                    if bytes > 0, bytes < size, cancelled.claim() { relay.cancel() }
                }
                let description = "\(volume), \(steps.count("bytes")) of \(steps.count("report")) progress reports had bytes, "
                    + (cancelled.isClaimed ? "cancelled" : "never cancelled")
                XCTAssertTrue(cancelled.isClaimed, "No report was between 0 and \(size) bytes: \(description)")
                XCTAssertEqual(CompletedTransferOutcome.resolve(error: error, isCancelling: false), .cancelled,
                               "\(description): \(text(error))")
                move.assertNothingChanged(description)
            }
        }
    }

    /// Uses only the parts of a move. The list of an unchanged tree never differs, its copy is complete,
    /// and removing both leaves nothing. If this fails on any volume, the rest of the move is not safe.
    func testVolumeMoveTreeIsCopiedAndRemovedInBothDirections() async throws {
        for volume in ["apfs", "case", "hfs"] + fat {
            let isFAT = fat.contains(volume), decomposesNames = isFAT || volume == "hfs"
            try await inBothDirections(on: volume) { direction in
                let isToVolume = direction.isToVolume
                // Only these sources can certainly keep compressed files. Many apps contain them.
                try verifyMovedTree(from: direction.from, to: direction.to, isFAT: isFAT,
                                    isCompressed: isToVolume || volume == "apfs", isTracked: volume == "apfs",
                                    decomposesNames: isToVolume && decomposesNames, direction.description)
            }
        }
    }

    /// Both directions also remove the source and the copy, like the test above.
    func testVolumeMoveTreeKeepsFinderInfo() async throws {
        for volume in ["apfs", "case", "hfs"] + fat {
            let isFAT = fat.contains(volume)
            let required = ["\(volume), to the volume, hidden color:", "\(volume), from the volume, hidden color:"]
                + (volume == "hfs" ? ["hfs, from the volume, source "] : [])
            try await recordingValues(on: [volume], containing: required) {
                try await inBothDirections(on: volume) {
                    try verifyMovedFinderInfo(from: $0.from, to: $0.to, isFAT: isFAT, $0.description,
                                              requireNoFailure: $0.requireNoFailure)
                }
            }
        }
    }

    /// A copy keeps the own entries of the source and gets only the inherited ones of its folder.
    func testVolumeMoveTreeWithInheritedAccessLists() async throws {
        for volume in ["apfs", "case", "hfs"] {
            try await recordingValues(on: [volume], containing: ["\(volume), to the volume", "\(volume), from the volume"]) {
                try await inBothDirections(on: volume) {
                    try verifyMovedAccessLists(from: $0.from, to: $0.to, $0.description)
                }
            }
        }
    }

    func testVolumeMoveTreeKeepsQuarantineOfLinks() async throws {
        for volume in ["apfs", "case", "hfs"] + fat {
            let isFAT = fat.contains(volume)
            try await inBothDirections(on: volume) {
                try verifyMovedLinkQuarantines(from: $0.from, to: $0.to, isFAT: isFAT, $0.description,
                                               requireNoFailure: $0.requireNoFailure)
            }
        }
    }

    /// Two names that differ only in their letter case would become one item.
    func testVolumeMoveTreeWithNamesOfDifferentCaseIsRefused() async throws {
        try await inChild(on: "case") { base in
            for isFolder in [true, false] {
                let local = URL(exactPath: physicalPath(try temporarySource()))
                let move = try TreeMove(root: base, from: URL(exactPath: physicalPath(base)), to: local)
                let description = isFolder ? "folders" : "files"
                XCTAssertEqual(mkdir(move.item, 0o755), 0, description)
                for name in ["A", "a"] {
                    let path = move.item + "/" + name
                    if isFolder { XCTAssertEqual(mkdir(path, 0o755), 0, description) }
                    try Data(name.utf8).write(to: URL(exactPath: isFolder ? path + "/" + name : path), options: .withoutOverwriting)
                }
                let before = try treeState(move.item), source = try move.list()
                guard case FileManagerError.destinationExists? = thrown({ _ = try move.copy(source) }) else {
                    XCTFail("The copy was not refused: \(description)")
                    return
                }
                XCTAssertEqual(try treeState(move.item), before, description)
                XCTAssertTrue(move.discardCopy(), description)
                XCTAssertEqual(try listedNames(atPath: local.path), [], description)
                var links: Set<FileObjectIdentity> = []
                try source.requireUnchanged(requiresRemoval: true)
                try source.remove(removedLinks: &links, calls: move.calls)
                XCTAssertEqual(try listedNames(atPath: base.path), [], description)
            }
        }
    }

    /// A collision between two real volumes asks and applies stored choices, and Undo returns everything.
    func testVolumeMoveAsksBetweenVolumes() async throws {
        let choices: [(stored: Bool, choice: CopyConflictChoice)] = [
            (false, .skip), (false, .cancel), (false, .keepBoth), (false, .replace),
            (true, .skip), (true, .keepBoth), (true, .replace)
        ]
        for (volume, like) in [("apfs", MoveMode.real)] + likes {
            for toImage in [true, false] {
                let isFAT = fat.contains(volume)
                try await inChild(on: [volume], "\(volume)-\(toImage ? "to" : "from")", limit: 60) { bases in
                    let base = bases[0], initialFailures = testRun?.failureCount ?? 0
                    func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    var caseIndex = 0
                    @MainActor func makePair() throws -> (from: MoveFixture, to: MoveFixture, states: ([String: String], [String: String])) {
                        caseIndex += 1
                        let imageBase = base.appendingPathComponent("case-\(caseIndex)")
                        try FileManager.default.createDirectory(at: imageBase, withIntermediateDirectories: false)
                        let image = try MoveFixture(in: imageBase, .real, like: like)
                        let local = try MoveFixture(in: try temporarySource(), .real)
                        let (from, to) = toImage ? (local, image) : (image, local)
                        XCTAssertNotEqual(try FileObjectIdentity.capture(at: from.url("source")).device,
                                          try FileObjectIdentity.capture(at: to.url("target")).device)
                        try from.put("source/first", .file, "first")
                        try from.put("source/item", .file, "moved")
                        try to.put("target/item", .file, "original")
                        try to.put("source/same", .file, "same moved")
                        try to.put("target/same", .file, "same original")
                        return (from, to, (try from.state(), try to.state()))
                    }
                    for bound in [true, false] {
                        func runMove(_ sources: [URL], _ questions: MoveQuestions, using to: MoveFixture) async throws -> [CopyItemResult] {
                            guard bound else {
                                return try await to.operations.moveAsync(sources, to: to.url("target"), progress: { _ in },
                                                                         resolveConflict: questions.resolver)
                            }
                            return try await to.operations.moveAsync(
                                sources, to: to.url("target"),
                                expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
                                expectedTargetIdentity: try FileObjectIdentity.capture(at: to.url("target")),
                                progress: { _ in }, resolveConflict: questions.resolver)
                        }
                        for (stored, choice) in choices {
                            let description = "\(volume) \(toImage) \(bound) stored=\(stored) \(choice)"
                            do {
                                let (from, to, states) = try makePair()
                                let beforeContents: [String: String] = [
                                    "first": contents(from.url("source/first")),
                                    "item": contents(from.url("source/item")),
                                    "origItem": contents(to.url("target/item")),
                                    "same": contents(to.url("source/same")),
                                    "origSame": contents(to.url("target/same"))
                                ]
                                let sources = [from.url("source/first")]
                                    + (stored ? [to.url("source/same")] : [])
                                    + [from.url("source/item")]
                                let questions = MoveQuestions([choice], applyToRemaining: stored)
                                let expectedAsked = stored
                                    ? [[physicalPath(to.url("source/same")), physicalPath(to.url("target/same"))]]
                                    : [[physicalPath(from.url("source/item")), physicalPath(to.url("target/item"))]]
                                if choice == .cancel {
                                    let error = await to.error { _ = try await runMove(sources, questions, using: to) }
                                    XCTAssertTrue(error is CancellationError, "\(description): \(text(error))")
                                    XCTAssertEqual(questions.asked, expectedAsked, description)
                                    XCTAssertEqual(to.hooks.count("trash") + from.hooks.count("trash"), 0, description)
                                    XCTAssertFalse(to.history.canUndo, description)
                                    try from.assertState(states.0, inodes: true, description)
                                    try to.assertState(states.1, inodes: true, description)
                                } else {
                                    var results: [CopyItemResult]?
                                    let moveError = await to.error { results = try await runMove(sources, questions, using: to) }
                                    XCTAssertNil(moveError, "\(description): \(text(moveError))")
                                    if let results, moveError == nil {
                                        XCTAssertEqual(questions.asked, expectedAsked, description)
                                        let expectedOutcomes: [CopyItemResult.Outcome] = switch choice {
                                        case .skip: stored ? [.moved, .skipped, .skipped] : [.moved, .skipped]
                                        case .keepBoth: stored ? [.moved, .keptBoth, .keptBoth] : [.moved, .keptBoth]
                                        case .replace: stored ? [.moved, .replaced, .replaced] : [.moved, .replaced]
                                        case .cancel: []
                                        }
                                        let expectedDestinations: [URL] = switch choice {
                                        case .skip, .replace:
                                            [to.url("target/first")]
                                                + (stored ? [to.url("target/same")] : [])
                                                + [to.url("target/item")]
                                        case .keepBoth:
                                            [to.url("target/first")]
                                                + (stored ? [to.url("target/same (2)")] : [])
                                                + [to.url("target/item (2)")]
                                        case .cancel: []
                                        }
                                        XCTAssertEqual(results.map(\.outcome), expectedOutcomes, description)
                                        XCTAssertEqual(results.map { physicalPath($0.source) }, sources.map(physicalPath), description)
                                        XCTAssertEqual(results.map { physicalPath($0.destination) },
                                                       expectedDestinations.map(physicalPath), description)
                                        XCTAssertEqual(to.hooks.count("trash") + from.hooks.count("trash"),
                                                       choice == .replace ? (stored ? 2 : 1) : 0, description)
                                        XCTAssertTrue(to.history.canUndo, description)
                                        let fromAfter = try from.state(), toAfter = try to.state()
                                        switch choice {
                                        case .skip:
                                            XCTAssertEqual(fromAfter.keys.sorted(), ["source/item"], description)
                                            XCTAssertEqual(toAfter.keys.sorted(),
                                                           ["source/same", "target/first", "target/item", "target/same"], description)
                                            XCTAssertEqual(contents(to.url("target/first")), beforeContents["first"], description)
                                            XCTAssertEqual(fromAfter["source/item"], states.0["source/item"], description)
                                            XCTAssertEqual(toAfter["target/item"], states.1["target/item"], description)
                                            XCTAssertEqual(toAfter["source/same"], states.1["source/same"], description)
                                            XCTAssertEqual(toAfter["target/same"], states.1["target/same"], description)
                                        case .keepBoth:
                                            XCTAssertEqual(fromAfter.keys.sorted(), [], description)
                                            XCTAssertEqual(toAfter.keys.sorted(), stored
                                                ? ["target/first", "target/item", "target/item (2)", "target/same", "target/same (2)"]
                                                : ["source/same", "target/first", "target/item", "target/item (2)", "target/same"],
                                                           description)
                                            XCTAssertEqual(contents(to.url("target/first")), beforeContents["first"], description)
                                            XCTAssertEqual(contents(to.url("target/item")), beforeContents["origItem"], description)
                                            XCTAssertEqual(contents(to.url("target/item (2)")), beforeContents["item"], description)
                                            XCTAssertEqual(contents(to.url("target/same")), beforeContents["origSame"], description)
                                            XCTAssertEqual(contents(to.url(stored ? "target/same (2)" : "source/same")),
                                                           beforeContents["same"], description)
                                        case .replace:
                                            XCTAssertEqual(fromAfter.keys.sorted(), [], description)
                                            XCTAssertEqual(toAfter.keys.sorted(), stored
                                                ? ["target/first", "target/item", "target/same", "trash/item", "trash/same"]
                                                : ["source/same", "target/first", "target/item", "target/same", "trash/item"],
                                                           description)
                                            XCTAssertEqual(contents(to.url("target/first")), beforeContents["first"], description)
                                            XCTAssertEqual(contents(to.url("target/item")), beforeContents["item"], description)
                                            XCTAssertEqual(contents(to.url("trash/item")), beforeContents["origItem"], description)
                                            if stored {
                                                XCTAssertEqual(contents(to.url("target/same")), beforeContents["same"], description)
                                                XCTAssertEqual(contents(to.url("trash/same")), beforeContents["origSame"], description)
                                            } else {
                                                XCTAssertEqual(contents(to.url("source/same")), beforeContents["same"], description)
                                                XCTAssertEqual(contents(to.url("target/same")), beforeContents["origSame"], description)
                                            }
                                        case .cancel: break
                                        }
                                        let undoError = await to.error { try to.history.undo() }
                                        XCTAssertNil(undoError, "\(description) undo: \(text(undoError))")
                                        if undoError == nil {
                                            XCTAssertFalse(to.history.canUndo, description)
                                            try from.assertState(states.0, inodes: false, modes: like != .copying, description)
                                            try to.assertState(states.1, inodes: false, modes: like != .copying, description)
                                        }
                                    }
                                }
                                assertNoLoneAttributeFiles(in: [from.root, to.root], description)
                            } catch {
                                XCTFail("\(description): \(text(error))")
                            }
                            if isFAT, hasFailed() {
                                return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                            }
                        }
                        let description = "\(volume) \(toImage) \(bound)"
                        do {
                            let (from, to, states) = try makePair()
                            func move(_ sources: [URL], _ questions: MoveQuestions) async throws -> [CopyItemResult] {
                                try await runMove(sources, questions, using: to)
                            }
                            let results = try await move([from.url("source/first")], MoveQuestions([]))
                            XCTAssertEqual(results.map(\.outcome), [.moved], description)
                            XCTAssertEqual(contents(to.url("target/first")).hasSuffix(" first"), true, description)
                            XCTAssertEqual(contents(from.url("source/first")), "missing", description)
                            try to.history.undo()
                            try from.assertState(states.0, inodes: false, modes: like != .copying, description)
                            try to.assertState(states.1, inodes: false, modes: like != .copying, description)
                            assertNoLoneAttributeFiles(in: [from.root, to.root], description)
                        } catch {
                            XCTFail("\(description): \(text(error))")
                        }
                        if isFAT, hasFailed() {
                            return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                        }
                    }
                }
            }
        }
    }

    /// Forced ENOTSUP on the first cross-volume swap or exclusive rename must enter the verified
    /// cross-volume move path (through `calls.remove`) and never the same-volume fallback.
    func testVolumeMoveForcedENOTSUPNeverUsesTheFallback() async throws {
        for volume in ["apfs", "exfat"] {
            let isFAT = fat.contains(volume)
            try await inChild(on: [volume], volume) { bases in
                let base = bases[0], initialFailures = testRun?.failureCount ?? 0
                func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                var caseIndex = 0
                for kind in [ExchangeItem.file, .folder] {
                    for choice in [CopyConflictChoice.replace, .keepBoth] {
                        let description = "\(volume) \(kind.rawValue) \(choice)"
                        do {
                            caseIndex += 1
                            let imageBase = base.appendingPathComponent("case-\(caseIndex)")
                            try FileManager.default.createDirectory(at: imageBase, withIntermediateDirectories: false)
                            let local = try MoveFixture(in: try temporarySource(), .real)
                            let image = try MoveFixture(in: imageBase, .real, like: isFAT ? .copying : .real)
                            let sourceDevice = try FileObjectIdentity.capture(at: local.url("source")).device
                            let targetDevice = try FileObjectIdentity.capture(at: image.url("target")).device
                            XCTAssertNotEqual(sourceDevice, targetDevice, description)
                            try local.put("source/item", kind, "moved")
                            try image.put("target/item", .file, "original")
                            let detail: TreeDetail = isFAT ? .contents : .copied
                            let sourceItem = local.url("source/item"), targetDir = image.url("target")
                            let sourceTreeBefore = try treeState(sourceItem.path, detail, skipsAttributeFiles: isFAT)
                            let originalContents = contents(image.url("target/item"))

                            let forcedCalls = StepLog(), statFailures = StepLog()
                            let flushLog = StepLog(), cloneLog = StepLog(), removeLog = RemovalLog()
                            let defaultCalls = FileOperationCalls()
                            image.hooks.call = { step, first, second in
                                var firstInfo = stat(), secondInfo = stat()
                                let firstParent = first.deletingLastPathComponent().path
                                let secondParent = second.deletingLastPathComponent().path
                                guard firstParent.withCString({ stat($0, &firstInfo) == 0 }) else {
                                    statFailures.add("stat-first-\(errno)", firstParent)
                                    return nil
                                }
                                guard secondParent.withCString({ stat($0, &secondInfo) == 0 }) else {
                                    statFailures.add("stat-second-\(errno)", secondParent)
                                    return nil
                                }
                                guard firstInfo.st_dev != secondInfo.st_dev else { return nil }
                                forcedCalls.add(step, "\(first.lastPathComponent)->\(second.lastPathComponent)")
                                return ENOTSUP
                            }
                            var calls = image.calls
                            calls.remove = { folder, name, flags in
                                var info = stat()
                                if fstat(folder, &info) == 0 {
                                    removeLog.add(device: info.st_dev, entry: "\(name) \(flags)")
                                } else {
                                    statFailures.add("fstat-\(errno)", name)
                                }
                                return defaultCalls.remove(folder, name, flags)
                            }
                            calls.flush = { descriptor, isFull in
                                flushLog.add(isFull ? "full" : "sync", "")
                                return defaultCalls.flush(descriptor, isFull)
                            }
                            calls.clone = { source, folder, name in
                                cloneLog.add("clone", name)
                                return defaultCalls.clone(source, folder, name)
                            }
                            let hooks = image.hooks
                            let operations = SafeFileOperations(history: image.history, copyFault: { event, source, destination in
                                _ = hooks.next(event)
                                try hooks.event(event, source, destination)
                            }, calls: calls)
                            let questions = MoveQuestions([choice])
                            var results: [CopyItemResult]?
                            let moveError = await image.error {
                                results = try await operations.moveAsync(
                                    [sourceItem], to: targetDir,
                                    expectedSourceIdentities: [try FileObjectIdentity.capture(at: sourceItem)],
                                    expectedTargetIdentity: try FileObjectIdentity.capture(at: targetDir),
                                    progress: { _ in }, resolveConflict: questions.resolver)
                            }
                            XCTAssertNil(moveError, "\(description): \(text(moveError))")
                            if let results, moveError == nil {
                                let copiedURL = image.url("target/" + (choice == .replace ? "item" : "item (2)"))
                                let expectedForced = [choice == .replace ? "swap 1" : "rename 1"]
                                XCTAssertEqual(statFailures.steps, [], description)
                                XCTAssertEqual(questions.asked, [[physicalPath(sourceItem), physicalPath(image.url("target/item"))]],
                                               description)
                                XCTAssertEqual(results.map(\.outcome), [choice == .replace ? .replaced : .keptBoth], description)
                                XCTAssertEqual(results.map { physicalPath($0.source) }, [physicalPath(sourceItem)], description)
                                XCTAssertEqual(results.map { physicalPath($0.destination) }, [physicalPath(copiedURL)], description)
                                XCTAssertEqual(forcedCalls.steps, expectedForced, description)
                                XCTAssertEqual(hooks.count("beforeVolumeCopy"), 1, description)
                                XCTAssertEqual(hooks.count("sourceCopied"), 0, description)
                                if choice == .keepBoth {
                                    XCTAssertEqual(hooks.count("publishStarting"), 0, description)
                                } else {
                                    XCTAssertEqual(hooks.count("volumeReplaceStarting"), 1, description)
                                    XCTAssertEqual(hooks.count("volumeReplaced"), 1, description)
                                    let log = hooks.log
                                    if let replaceStart = log.firstIndex(of: "volumeReplaceStarting 1"),
                                       let publishStart = log.firstIndex(of: "publishStarting 1") {
                                        XCTAssertGreaterThan(publishStart, replaceStart, "\(description): \(log)")
                                    }
                                }
                                XCTAssertGreaterThanOrEqual(flushLog.steps.count, 1, description)
                                XCTAssertGreaterThanOrEqual(flushLog.steps.filter { $0 == "full" }.count, 1, description)
                                XCTAssertEqual(cloneLog.steps.count, 0, description)
                                let sourceRemovals = removeLog.all.filter { $0.device == sourceDevice }.map(\.entry)
                                let targetRemovals = removeLog.all.filter { $0.device == targetDevice }.map(\.entry)
                                let otherRemovals = removeLog.all.filter { $0.device != sourceDevice && $0.device != targetDevice }
                                XCTAssertEqual(sourceRemovals,
                                               kind == .file ? ["item 0"] : ["child 0", "empty 0", "link 0", "item \(AT_REMOVEDIR)"],
                                               description)
                                XCTAssertEqual(targetRemovals, (isFAT && choice == .replace && kind == .file) ? ["item 0"] : [],
                                               description)
                                XCTAssertTrue(otherRemovals.isEmpty, "\(description): \(otherRemovals)")
                                XCTAssertEqual(try local.state().keys.sorted(), [], description)
                                XCTAssertEqual(try image.state().keys.sorted(),
                                               choice == .replace ? ["target/item", "trash/item"] : ["target/item", "target/item (2)"],
                                               description)
                                XCTAssertEqual(try treeState(copiedURL.path, detail, skipsAttributeFiles: isFAT),
                                               sourceTreeBefore, description)
                                XCTAssertEqual(try listedNames(atPath: targetDir.path).filter {
                                    $0.hasPrefix(".range-commander-recovery-")
                                }, [], description)
                                XCTAssertEqual(try FileObjectIdentity.capture(at: copiedURL).device, targetDevice, description)
                                XCTAssertEqual(hooks.count("trash"), choice == .replace ? 1 : 0, description)
                                XCTAssertEqual(local.hooks.count("trash"), 0, description)
                                XCTAssertEqual(contents(image.url(choice == .replace ? "trash/item" : "target/item")),
                                               originalContents, description)
                                XCTAssertTrue(image.history.canUndo, description)
                                removeLog.clear()
                                let undoError = await image.error { try image.history.undo() }
                                XCTAssertNil(undoError, "\(description) undo: \(text(undoError))")
                                if undoError == nil {
                                    XCTAssertFalse(image.history.canUndo, description)
                                    XCTAssertEqual(forcedCalls.steps, expectedForced, description)
                                    XCTAssertEqual(statFailures.steps, [], description)
                                    XCTAssertEqual(removeLog.all.filter { $0.device == sourceDevice }.map(\.entry), [], description)
                                    XCTAssertEqual(try local.state().keys.sorted(), ["source/item"], description)
                                    XCTAssertEqual(try image.state().keys.sorted(), ["target/item"], description)
                                    XCTAssertEqual(try treeState(sourceItem.path, detail, skipsAttributeFiles: isFAT),
                                                   sourceTreeBefore, description)
                                    XCTAssertEqual(contents(image.url("target/item")), originalContents, description)
                                    XCTAssertEqual(try listedNames(atPath: image.url("trash").path), [], description)
                                }
                            }
                            assertNoLoneAttributeFiles(in: [local.root, image.root], description)
                        } catch {
                            XCTFail("\(description): \(text(error))")
                        }
                        if isFAT, hasFailed() {
                            return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                        }
                    }
                }
            }
        }
    }

    /// Overlapping sources that live on the target volume are renamed there and never enter the
    /// cross-volume overlap refusal for the copied source on the local disk.
    func testVolumeMoveAllowsOverlappingSourcesOnTheTargetVolume() async throws {
        for volume in ["apfs", "exfat"] {
            let isFAT = fat.contains(volume), description = volume
            try await inChild(on: [volume], volume) { bases in
                let base = bases[0], imageBase = base.appendingPathComponent("case-1")
                try FileManager.default.createDirectory(at: imageBase, withIntermediateDirectories: false)
                let local = try MoveFixture(in: try temporarySource(), .real)
                let image = try MoveFixture(in: imageBase, .real, like: isFAT ? .copying : .real)
                let sourceDevice = try FileObjectIdentity.capture(at: local.url("source")).device
                let targetDevice = try FileObjectIdentity.capture(at: image.url("target")).device
                XCTAssertNotEqual(sourceDevice, targetDevice, description)
                try local.put("source/a", .file, "from local")
                try FileManager.default.createDirectory(at: image.url("source/F/sub"), withIntermediateDirectories: true)
                try image.put("source/F/sub/child", .file, "inside sub")

                let copyDetail: TreeDetail = isFAT ? .contents : .copied
                // `.removal` on APFS checks contents, xattrs, mode, ACL, flags, owner, identity and file mtime
                // while omitting folder mtime (which changes when `sub` leaves and returns to `F`).
                let folderUndoDetail: TreeDetail = isFAT ? .contents : .removal
                let aBefore = try treeState(local.url("source/a").path, copyDetail, skipsAttributeFiles: isFAT)
                let subBefore = try treeState(image.url("source/F/sub").path, copyDetail, skipsAttributeFiles: isFAT)
                let fBefore = try treeState(image.url("source/F").path, folderUndoDetail, skipsAttributeFiles: isFAT)
                let aContents = contents(local.url("source/a"))
                let childContents = contents(image.url("source/F/sub/child"))

                let removeLog = RemovalLog(), statFailures = StepLog(), trashLog = StepLog(), copyEvents = StepLog()
                let defaultCalls = FileOperationCalls(), hooks = image.hooks
                var calls = FileOperationCalls()
                calls.trash = { item in
                    trashLog.add("trash", item.lastPathComponent)
                    throw Injected()
                }
                calls.remove = { folder, name, flags in
                    var info = stat()
                    if fstat(folder, &info) == 0 {
                        removeLog.add(device: info.st_dev, entry: "\(name) \(flags)")
                    } else {
                        statFailures.add("fstat-\(errno)", name)
                    }
                    return defaultCalls.remove(folder, name, flags)
                }
                let operations = SafeFileOperations(history: image.history, copyFault: { event, source, destination in
                    _ = hooks.next(event)
                    if event == "beforeVolumeCopy" { copyEvents.add(event, source.lastPathComponent) }
                    try hooks.event(event, source, destination)
                }, calls: calls)
                let sources = [local.url("source/a"), image.url("source/F/sub"), image.url("source/F")]
                // Every destination is free, so one question already fails the test.
                let questions = MoveQuestions([])
                var results: [CopyItemResult]?
                let moveError = await image.error {
                    results = try await operations.moveAsync(sources, to: image.url("target"), progress: { _ in },
                                                             resolveConflict: questions.resolver)
                }
                XCTAssertNil(moveError, "\(description): \(text(moveError))")
                if let results, moveError == nil {
                    XCTAssertEqual(statFailures.steps, [], description)
                    XCTAssertEqual(questions.asked, [], description)
                    XCTAssertEqual(results.map(\.outcome), [.moved, .moved, .moved], description)
                    XCTAssertEqual(results.map { physicalPath($0.source) }, sources.map(physicalPath), description)
                    XCTAssertEqual(results.map { physicalPath($0.destination) },
                                   [image.url("target/a"), image.url("target/sub"), image.url("target/F")].map(physicalPath),
                                   description)
                    XCTAssertEqual(hooks.count("beforeVolumeCopy"), 1, description)
                    XCTAssertEqual(copyEvents.names, ["a"], description)
                    XCTAssertEqual(removeLog.all.filter { $0.device == sourceDevice }.map(\.entry), ["a 0"], description)
                    XCTAssertEqual(removeLog.all.filter { $0.device != sourceDevice }.map(\.entry), [], description)
                    XCTAssertEqual(trashLog.steps.count, 0, description)
                    XCTAssertEqual(try local.state().keys.sorted(), [], description)
                    XCTAssertEqual(try image.state().keys.sorted(), ["target/F", "target/a", "target/sub"], description)
                    XCTAssertEqual(try listedNames(atPath: image.url("target/F").path), [], description)
                    XCTAssertEqual(try listedNames(atPath: image.url("target/sub").path).filter { !isFAT || !$0.hasPrefix("._") },
                                   ["child"], description)
                    XCTAssertEqual(contents(image.url("target/a")), aContents, description)
                    XCTAssertEqual(contents(image.url("target/sub/child")), childContents, description)
                    XCTAssertEqual(try treeState(image.url("target/a").path, copyDetail, skipsAttributeFiles: isFAT),
                                   aBefore, description)
                    XCTAssertEqual(try treeState(image.url("target/sub").path, copyDetail, skipsAttributeFiles: isFAT),
                                   subBefore, description)
                    XCTAssertTrue(image.history.canUndo, description)
                    let undoError = await image.error { try image.history.undo() }
                    XCTAssertNil(undoError, "\(description) undo: \(text(undoError))")
                    if undoError == nil {
                        XCTAssertFalse(image.history.canUndo, description)
                        XCTAssertEqual(trashLog.steps.count, 0, description)
                        XCTAssertEqual(try local.state().keys.sorted(), ["source/a"], description)
                        XCTAssertEqual(try image.state().keys.sorted(), ["source/F"], description)
                        XCTAssertEqual(try listedNames(atPath: image.url("target").path), [], description)
                        XCTAssertEqual(contents(local.url("source/a")), aContents, description)
                        XCTAssertEqual(contents(image.url("source/F/sub/child")), childContents, description)
                        XCTAssertEqual(try treeState(local.url("source/a").path, copyDetail, skipsAttributeFiles: isFAT),
                                       aBefore, description)
                        XCTAssertEqual(try treeState(image.url("source/F").path, folderUndoDetail, skipsAttributeFiles: isFAT),
                                       fBefore, description)
                    }
                }
                assertNoLoneAttributeFiles(in: [local.root, image.root], description)
            }
        }
    }

    /// Replace between real volumes returns both items cleanly after an error in the hidden folder
    /// or after the original was moved to the test's own Trash.
    func testVolumeMoveReplaceReturnsBothItemsAfterAnError() async throws {
        for volume in ["apfs", "case", "hfs"] + fat {
            let isFAT = fat.contains(volume)
            let namePairs: [(source: String, target: String, accented: Bool)] = [("item", "item", false)]
                + (["hfs", "exfat", "fat32"].contains(volume)
                    ? [(VolumeMoveNames.composed, VolumeMoveNames.decomposed, true),
                       (VolumeMoveNames.decomposed, VolumeMoveNames.composed, true)]
                    : [])
            for toImage in [true, false] {
                try await inChild(on: [volume], "\(volume)-\(toImage ? "to" : "from")", limit: 60) { bases in
                    let base = bases[0], initialFailures = testRun?.failureCount ?? 0
                    @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    var caseIndex = 0
                    for kind in [ExchangeItem.file, .emptyFile, .folder] {
                        for pair in namePairs {
                            for point in ["volumeReplaced", "beforeFinishing"] {
                                let description = "\(volume) \(toImage ? "to" : "from") \(kind.rawValue) "
                                    + "\(pair.accented ? (pair.source.utf8.elementsEqual(VolumeMoveNames.composed.utf8) ? "nfc-nfd" : "nfd-nfc") : "ascii") \(point)"
                                do {
                                    caseIndex += 1
                                    let imageBase = base.appendingPathComponent("case-\(caseIndex)")
                                    try FileManager.default.createDirectory(at: imageBase, withIntermediateDirectories: false)
                                    let setup = try makeVolumePair(imageBase: imageBase, imageVolume: volume, toImage: toImage, description)
                                    let from = setup.from, to = setup.to
                                    let sourceURL = URL(exactPath: from.root.path + "/source/" + pair.source)
                                    let targetURL = URL(exactPath: to.root.path + "/target/" + pair.target)
                                    try from.put("source/" + pair.source, kind, "moved")
                                    if kind == .folder, pair.accented { try addAccentedChildren(to: sourceURL) }
                                    try to.put("target/" + pair.target, kind, "original")

                                    let sourceDetail: TreeDetail = setup.fromIsFAT ? .contents : .exact
                                    let originalDetail: TreeDetail = setup.toIsFAT ? .contents : .removal
                                    let sourceBefore = try treeState(sourceURL.path, sourceDetail,
                                                                     skipsAttributeFiles: setup.fromIsFAT, decomposesNames: true)
                                    let sourceIdentityBefore = try FileObjectIdentity.capture(at: sourceURL)
                                    let originalBefore = try treeState(targetURL.path, originalDetail,
                                                                       skipsAttributeFiles: setup.toIsFAT, decomposesNames: true)

                                    let removals = RemoveCallLog(), hooked = OnceFlag()
                                    let operations = loggedOperations(for: to, removals: removals)
                                    to.hooks.event = { event, _, _ in
                                        guard event == point, hooked.claim() else { return }
                                        throw Injected()
                                    }
                                    let questions = MoveQuestions([.replace])
                                    let error = await to.error {
                                        _ = try await moveWithIdentities([sourceURL], to: to, using: operations, questions: questions)
                                    }
                                    XCTAssertTrue(hooked.isClaimed, "\(description): hook \(point) did not run")
                                    XCTAssertTrue(error is Injected, "\(description): \(text(error))")
                                    XCTAssertEqual(questions.asked,
                                                   [[physicalPath(sourceURL), physicalPath(to.url("target").appendingPathComponent(pair.source))]],
                                                   description)
                                    XCTAssertEqual(to.hooks.count("volumeReplaced"), 1, description)
                                    XCTAssertEqual(to.hooks.count("trash") + from.hooks.count("trash"),
                                                   point == "beforeFinishing" ? 1 : 0, description)
                                    XCTAssertFalse(to.history.canUndo, description)
                                    XCTAssertEqual(try from.state(exactNames: false).keys.sorted(), ["source/\(pair.source)"], description)
                                    XCTAssertEqual(try to.state(exactNames: false).keys.sorted(), ["target/\(pair.target)"], description)
                                    try assertNoHiddenOrTrash(in: to, description)
                                    XCTAssertEqual(try treeState(sourceURL.path, sourceDetail,
                                                                 skipsAttributeFiles: setup.fromIsFAT, decomposesNames: true),
                                                   sourceBefore, description)
                                    if setup.fromIsFAT, kind != .emptyFile {
                                        XCTAssertEqual(try FileObjectIdentity.capture(at: sourceURL), sourceIdentityBefore, description)
                                    }
                                    XCTAssertEqual(try treeState(targetURL.path, originalDetail,
                                                                 skipsAttributeFiles: setup.toIsFAT, decomposesNames: true),
                                                   originalBefore, description)

                                    let hasStagingCopy = setup.toIsFAT && (kind == .file || kind == .emptyFile)
                                    let expectedTargetRemovals: [(name: String, flags: Int32)] = (hasStagingCopy ? [(pair.target, Int32(0))] : [])
                                        + expectedRemovalEntries(for: kind, rootName: "copy", hasAccentedChildren: kind == .folder && pair.accented)
                                    assertRemovals(removals, on: setup.sourceDevice, expected: [], isFAT: setup.fromIsFAT, description)
                                    assertRemovals(removals, on: setup.targetDevice, expected: expectedTargetRemovals,
                                                   isFAT: setup.toIsFAT, unorderedChildren: kind == .folder && pair.accented, description)
                                    assertNoOtherDeviceRemovals(removals, allowed: [setup.sourceDevice, setup.targetDevice], description)
                                    assertNoLoneAttributeFiles(in: [from.root, to.root], description)
                                } catch {
                                    XCTFail("\(description): \(text(error))")
                                }
                                if isFAT, hasFailed() {
                                    return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Real cross-volume Undo returns free-name moves, Replace (including copied originals) and Keep Both in both directions.
    func testVolumeMoveUndoReturnsEverythingInBothDirections() async throws {
        var cases: [VolumeMoveCase] = []
        for kind in [ExchangeItem.file, .emptyFile, .folder] {
            for (tag, name, accented) in [("ascii", "item", false), ("nfc", VolumeMoveNames.composed, true),
                                          ("nfd", VolumeMoveNames.decomposed, true)] {
                cases.append(VolumeMoveCase(label: "free-\(kind.rawValue)-\(tag)", mode: .free,
                                            sourceKind: kind, targetKind: nil, sourceName: name, targetName: name, accented: accented))
            }
        }
        for (src, dst) in [(ExchangeItem.file, ExchangeItem.file), (.emptyFile, .emptyFile), (.folder, .folder),
                           (.folder, .file), (.file, .folder)] {
            cases.append(VolumeMoveCase(label: "replace-\(src.rawValue)-over-\(dst.rawValue)", mode: .replace,
                                        sourceKind: src, targetKind: dst, sourceName: "item", targetName: "item", accented: false))
        }
        for kind in [ExchangeItem.file, .emptyFile, .folder] {
            for (tag, srcName, dstName) in [("nfc-nfd", VolumeMoveNames.composed, VolumeMoveNames.decomposed),
                                            ("nfd-nfc", VolumeMoveNames.decomposed, VolumeMoveNames.composed)] {
                cases.append(VolumeMoveCase(label: "replace-\(kind.rawValue)-\(tag)", mode: .replace,
                                            sourceKind: kind, targetKind: kind, sourceName: srcName, targetName: dstName, accented: true))
            }
        }
        for kind in [ExchangeItem.file, .emptyFile, .folder] {
            cases.append(VolumeMoveCase(label: "keepBoth-\(kind.rawValue)", mode: .keepBoth,
                                        sourceKind: kind, targetKind: .file, sourceName: "item", targetName: "item", accented: false))
        }

        for volume in ["apfs", "hfs"] + fat {
            let isFAT = fat.contains(volume)
            for toImage in [true, false] {
                try await inChild(on: [volume], "\(volume)-\(toImage ? "to" : "from")", limit: 60) { bases in
                    let base = bases[0], initialFailures = testRun?.failureCount ?? 0
                    @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    for (index, item) in cases.enumerated() {
                        let description = "\(volume) \(toImage ? "to" : "from") \(item.label)"
                        do {
                            let imageBase = base.appendingPathComponent("case-\(index + 1)")
                            try FileManager.default.createDirectory(at: imageBase, withIntermediateDirectories: false)
                            let setup = try makeVolumePair(imageBase: imageBase, imageVolume: volume, toImage: toImage, description)
                            try await verifyVolumeMoveAndUndo(
                                item, from: setup.from, to: setup.to,
                                fromIsFAT: setup.fromIsFAT, toIsFAT: setup.toIsFAT, description)
                        } catch {
                            XCTFail("\(description): \(text(error))")
                        }
                        if isFAT, hasFailed() {
                            return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                        }
                    }
                }
            }
        }
    }

    /// Undo keeps the returned source unchanged (times, size, device, and inode for non-empty items)
    /// across a long copy of a 3 MiB original on measured real volumes.
    func testVolumeMoveUndoKeepsTheReturnedItemDuringALongCopy() async throws {
        let pairs: [(source: String, target: String)] = [("exfat", "fat32"), ("fat32", "exfat"), ("hfs", "exfat")]
        for pair in pairs {
            let prefix = "VOLUMEMOVE G4 R5 \(pair.source) to \(pair.target):"
            try await recordingValues(on: [pair.source, pair.target], containing: [prefix]) {
                try await inChild(on: [pair.source, pair.target], "\(pair.source)-to-\(pair.target)", limit: 60) { bases in
                    let initialFailures = testRun?.failureCount ?? 0
                    @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    let measuredTypes: Set<String> = ["apfs", "hfs", "exfat", "msdos"]
                    let fromType = try volumeType(bases[0].path), toType = try volumeType(bases[1].path)
                    XCTAssertTrue(measuredTypes.contains(fromType), "\(prefix) unmeasured source volume type: \(fromType)")
                    XCTAssertTrue(measuredTypes.contains(toType), "\(prefix) unmeasured target volume type: \(toType)")
                    guard measuredTypes.contains(fromType), measuredTypes.contains(toType) else { return }

                    let fromIsFAT = fat.contains(pair.source), toIsFAT = fat.contains(pair.target)
                    for (index, kind) in [ExchangeItem.file, .emptyFile, .folder].enumerated() {
                        let description = "\(pair.source) to \(pair.target) \(kind.rawValue)"
                        do {
                            let fromBase = bases[0].appendingPathComponent("case-\(index + 1)")
                            let toBase = bases[1].appendingPathComponent("case-\(index + 1)")
                            try FileManager.default.createDirectory(at: fromBase, withIntermediateDirectories: false)
                            try FileManager.default.createDirectory(at: toBase, withIntermediateDirectories: false)
                            let from = try MoveFixture(in: fromBase, .real, like: moveMode(for: pair.source))
                            let to = try MoveFixture(in: toBase, .real, like: moveMode(for: pair.target))
                            let sourcePath = from.root.path + "/source/item"
                            let statTargets: [(label: String, path: String)] = [("item", sourcePath)]
                                + (kind == .folder ? [("child", sourcePath + "/child"), ("empty", sourcePath + "/empty")] : [])
                            let measurement = UndoMeasurement(), returnHook = OnceFlag(), removeHook = OnceFlag()
                            let item = VolumeMoveCase(label: kind.rawValue, mode: .replace, sourceKind: kind,
                                                      targetKind: .large, sourceName: "item", targetName: "item", accented: false)
                            try await verifyVolumeMoveAndUndo(
                                item, from: from, to: to, fromIsFAT: fromIsFAT, toIsFAT: toIsFAT,
                                beforeRemove: {
                                    guard measurement.isArmed, removeHook.claim() else { return }
                                    measurement.setSecond(DiskImageExchangeTests.readStatSnapshot(targets: statTargets))
                                },
                                beforeUndo: {
                                    to.hooks.reset()
                                    measurement.arm()
                                    to.hooks.event = { event, _, _ in
                                        guard event == "returnStarting", returnHook.claim() else { return }
                                        measurement.setFirst(DiskImageExchangeTests.readStatSnapshot(targets: statTargets))
                                        Thread.sleep(forTimeInterval: 3)
                                    }
                                },
                                afterUndo: {
                                    let third = DiskImageExchangeTests.readStatSnapshot(targets: statTargets)
                                    let first = measurement.first, second = measurement.second
                                    // Write every reading before any check, even if Undo failed.
                                    self.recordReadings(prefix: prefix, kind: kind.rawValue, first: first, second: second, third: third)
                                    XCTAssertTrue(returnHook.isClaimed, "\(description): returnStarting did not run")
                                    XCTAssertTrue(removeHook.isClaimed, "\(description): remove did not run")
                                    XCTAssertEqual(to.hooks.count("returnStarting"), 1, description)
                                    if let first, let second {
                                        let elapsedNs = second.uptimeNs >= first.uptimeNs ? second.uptimeNs - first.uptimeNs : 0
                                        XCTAssertGreaterThanOrEqual(elapsedNs, 3_000_000_000, "\(description): elapsed \(elapsedNs) ns")
                                        self.assertSamplesMatch(first.samples, second.samples, "\(description) reading 1 vs 2")
                                        self.assertSamplesMatch(second.samples, third.samples, "\(description) reading 2 vs 3")
                                    } else {
                                        XCTFail("\(description): missing reading (first=\(first != nil), second=\(second != nil))")
                                    }
                                },
                                description)
                        } catch {
                            XCTFail("\(description): \(text(error))")
                        }
                        if hasFailed() {
                            return XCTFail("\(description) failed, so nothing else runs on this pair. The rest is UNVERIFIED.")
                        }
                    }
                }
            }
        }
    }

    /// Refuses moving out of a 0555 folder on APFS/HFS+, cleanly refuses Undo back into a 0555 folder
    /// or through a switched parent symlink, and succeeds once permissions or the link are restored.
    /// Note: A2 proves refusal of a switched parent folder on another volume (device, inode, kind and
    /// creation time together), not refusal solely because of `st_dev`. A3 stays UNVERIFIED.
    func testVolumeMoveRefusesReadOnlyFoldersAndASwitchedLink() async throws {
        for volume in ["apfs", "hfs"] {
            try await inChild(on: [volume], "\(volume)-readonly", limit: 60) { bases in
                let base = bases[0], initialFailures = testRun?.failureCount ?? 0
                @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                do {
                    // A1a: forward move out of a 0555 folder on the image.
                    let descA1a = "\(volume) A1a"
                    let roA1a = FileDropPlanner.physicalSystemAliasURL(base.appendingPathComponent("a1a-ro"))
                    let targetA1a = FileDropPlanner.physicalSystemAliasURL(try temporarySource().appendingPathComponent("target"))
                    try FileManager.default.createDirectory(at: roA1a, withIntermediateDirectories: false)
                    try FileManager.default.createDirectory(at: targetA1a, withIntermediateDirectories: false)
                    let itemA1a = roA1a.appendingPathComponent("item")
                    try ExchangeItem.file.create(at: itemA1a.path, "readonly-source")
                    let devFrom = try FileObjectIdentity.capture(at: roA1a).device
                    let devTo = try FileObjectIdentity.capture(at: targetA1a).device
                    try requirePreparation(devFrom != devTo, descA1a, measured: "sourceDev=\(devFrom) targetDev=\(devTo)")
                    defer { _ = chmod(roA1a.path, 0o755) }
                    guard chmod(roA1a.path, 0o555) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let modeA1a = try lstatInfo(roA1a.path).st_mode & 0o7777
                    let accessA1a = faccessat(AT_FDCWD, itemA1a.path, _DELETE_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW)
                    let accessErrA1a = errno
                    try requirePreparation(
                        modeA1a == 0o555 && accessA1a == -1 && accessErrA1a == EACCES, descA1a,
                        measured: "mode=\(String(modeA1a, radix: 8)) faccessat=\(accessA1a) errno=\(accessErrA1a)")

                    let roBeforeA1a = try completeState(of: roA1a.path)
                    let targetBeforeA1a = try completeState(of: targetA1a.path)
                    let scenarioA1a = VolumeMoveScenario()
                    let errorA1a = await scenarioA1a.error {
                        try await moveWithoutResolver([itemA1a], to: targetA1a, using: scenarioA1a)
                    }
                    assertExactError(errorA1a, is: .moveFailed(itemA1a, EACCES), descA1a)
                    XCTAssertEqual(scenarioA1a.hooks.count("beforeVolumeCopy"), 0, descA1a)
                    XCTAssertEqual(try completeState(of: roA1a.path), roBeforeA1a, descA1a)
                    XCTAssertEqual(try completeState(of: targetA1a.path), targetBeforeA1a, descA1a)
                    XCTAssertEqual(try lstatInfo(roA1a.path).st_mode & 0o7777, 0o555, descA1a)
                    XCTAssertFalse(scenarioA1a.history.canUndo, descA1a)
                    XCTAssertEqual(scenarioA1a.hooks.count("trash"), 0, descA1a)
                    assertNoLoneAttributeFiles(in: [roA1a, targetA1a], descA1a)
                    guard !hasFailed() else { return }

                    // A1b: Undo back into a 0555 folder on the image, then succeed after 0755.
                    let descA1b = "\(volume) A1b"
                    let roA1b = FileDropPlanner.physicalSystemAliasURL(base.appendingPathComponent("a1b-ro"))
                    let targetA1b = FileDropPlanner.physicalSystemAliasURL(try temporarySource().appendingPathComponent("target"))
                    try FileManager.default.createDirectory(at: roA1b, withIntermediateDirectories: false)
                    try FileManager.default.createDirectory(at: targetA1b, withIntermediateDirectories: false)
                    let sourceA1b = roA1b.appendingPathComponent("item")
                    let destA1b = targetA1b.appendingPathComponent("item")
                    try ExchangeItem.file.create(at: sourceA1b.path, "readonly-undo")
                    let originalContents = contents(sourceA1b)
                    let devFromB = try FileObjectIdentity.capture(at: roA1b).device
                    let devToB = try FileObjectIdentity.capture(at: targetA1b).device
                    try requirePreparation(devFromB != devToB, descA1b, measured: "sourceDev=\(devFromB) targetDev=\(devToB)")

                    let scenarioA1b = VolumeMoveScenario()
                    let moveErr = await scenarioA1b.error {
                        try await moveWithoutResolver([sourceA1b], to: targetA1b, using: scenarioA1b)
                    }
                    XCTAssertNil(moveErr, "\(descA1b) move: \(text(moveErr))")
                    XCTAssertEqual(contents(destA1b), originalContents, descA1b)
                    XCTAssertEqual(try listedNames(atPath: roA1b.path), [], descA1b)
                    XCTAssertTrue(scenarioA1b.history.canUndo, descA1b)
                    XCTAssertEqual(scenarioA1b.hooks.count("trash"), 0, descA1b)
                    guard !hasFailed() else { return }

                    defer { _ = chmod(roA1b.path, 0o755) }
                    guard chmod(roA1b.path, 0o555) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let modeA1b = try lstatInfo(roA1b.path).st_mode & 0o7777
                    let accessA1b = faccessat(AT_FDCWD, roA1b.path, W_OK, AT_EACCESS)
                    let accessErrA1b = errno
                    try requirePreparation(
                        modeA1b == 0o555 && accessA1b == -1 && accessErrA1b == EACCES, descA1b,
                        measured: "mode=\(String(modeA1b, radix: 8)) faccessat=\(accessA1b) errno=\(accessErrA1b)")

                    let destBeforeUndo = try completeState(of: targetA1b.path)
                    let roBeforeUndo = try completeState(of: roA1b.path)
                    let undo1 = try await runUndo(scenarioA1b.history)
                    assertExactError(undo1.error, is: .writeFailed(sourceA1b, EACCES), "\(descA1b) undo1")
                    XCTAssertEqual(scenarioA1b.hooks.count("beforeVolumeUndoCopy"), 1, descA1b)
                    XCTAssertEqual(scenarioA1b.hooks.count("beforeVolumeUndoFinishing"), 0, descA1b)
                    XCTAssertEqual(try completeState(of: targetA1b.path), destBeforeUndo, descA1b)
                    XCTAssertEqual(try completeState(of: roA1b.path), roBeforeUndo, descA1b)
                    XCTAssertEqual(try lstatInfo(roA1b.path).st_mode & 0o7777, 0o555, descA1b)
                    XCTAssertEqual(PathOccupancy.check(sourceA1b), .free, descA1b)
                    assertCleanUndoRefusal(undo1, in: scenarioA1b.history, "\(descA1b) undo1")
                    XCTAssertEqual(scenarioA1b.hooks.count("trash"), 0, descA1b)
                    guard !hasFailed() else { return }

                    guard chmod(roA1b.path, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let undo2 = try await runUndo(scenarioA1b.history)
                    assertUndoSucceeded(undo2, expectedCompleted: [destA1b], in: scenarioA1b.history, "\(descA1b) undo2")
                    XCTAssertEqual(contents(sourceA1b), originalContents, descA1b)
                    XCTAssertEqual(try listedNames(atPath: targetA1b.path), [], descA1b)
                    XCTAssertEqual(scenarioA1b.hooks.count("beforeVolumeUndoCopy"), 2, descA1b)
                    XCTAssertEqual(scenarioA1b.hooks.count("beforeVolumeUndoFinishing"), 1, descA1b)
                    XCTAssertEqual(scenarioA1b.hooks.count("trash"), 0, descA1b)
                    assertNoLoneAttributeFiles(in: [roA1b, targetA1b], descA1b)
                } catch is PreparationFailed {
                    return
                } catch {
                    XCTFail("\(volume) A1: \(text(error))")
                }
            }
        }

        // A2: switched parent symlink pointing from apfs/dirA to case/dirB.
        try await inChild(on: ["apfs", "case"], "a2-switched-link", limit: 60) { bases in
            let desc = "A2 switched-link", initialFailures = testRun?.failureCount ?? 0
            @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
            do {
                let dirA = FileDropPlanner.physicalSystemAliasURL(bases[0].appendingPathComponent("dirA"))
                let dirB = FileDropPlanner.physicalSystemAliasURL(bases[1].appendingPathComponent("dirB"))
                let localRoot = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                let target = localRoot.appendingPathComponent("target")
                let link = localRoot.appendingPathComponent("link")
                try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                let devA = try FileObjectIdentity.capture(at: dirA).device
                let devB = try FileObjectIdentity.capture(at: dirB).device
                let devTarget = try FileObjectIdentity.capture(at: target).device
                try requirePreparation(
                    devA != devB && devA != devTarget, desc,
                    measured: "devA=\(devA) devB=\(devB) devTarget=\(devTarget)")

                let realItem = dirA.appendingPathComponent("item")
                try ExchangeItem.file.create(at: realItem.path, "linked-source")
                let originalContents = contents(realItem)

                var linkIdentity: FileObjectIdentity?
                @MainActor func switchLink(to destination: URL, _ step: String) throws {
                    var info = stat()
                    if lstat(link.path, &info) == 0 {
                        let matchesOurs = linkIdentity == nil || FileObjectIdentity(info) == linkIdentity
                        try requirePreparation(
                            (info.st_mode & S_IFMT) == S_IFLNK && matchesOurs, "\(desc) \(step)",
                            measured: "mode=\(String(info.st_mode, radix: 8)) matchesOurs=\(matchesOurs)")
                        guard unlink(link.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    }
                    guard symlink(destination.path, link.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    linkIdentity = try FileObjectIdentity.capture(at: link)
                }
                defer {
                    var info = stat()
                    let code: Int32 = lstat(link.path, &info) == 0 ? 0 : errno
                    if code == ENOENT {
                        _ = symlink(dirA.path, link.path)
                    } else if code == 0, (info.st_mode & S_IFMT) == S_IFLNK,
                              let expected = linkIdentity, FileObjectIdentity(info) == expected {
                        if unlink(link.path) == 0 { _ = symlink(dirA.path, link.path) }
                    }
                }

                try switchLink(to: dirA, "initial")
                let linkItem = link.appendingPathComponent("item")
                let destItem = target.appendingPathComponent("item")
                let scenario = VolumeMoveScenario()
                // No fixed identities: the source path intentionally goes through `link`.
                let moveErr = await scenario.error {
                    try await scenario.operations.moveAsync([linkItem], to: target, progress: { _ in })
                }
                XCTAssertNil(moveErr, "\(desc) move: \(text(moveErr))")
                XCTAssertEqual(contents(destItem), originalContents, desc)
                XCTAssertEqual(try listedNames(atPath: dirA.path), [], desc)
                XCTAssertEqual(try listedNames(atPath: dirB.path), [], desc)
                XCTAssertTrue(scenario.history.canUndo, desc)
                XCTAssertEqual(scenario.hooks.count("trash"), 0, desc)
                guard !hasFailed() else { return }

                try switchLink(to: dirB, "switch-to-dirB")
                let destBefore = try completeState(of: target.path)
                let dirABefore = try completeState(of: dirA.path)
                let dirBBefore = try completeState(of: dirB.path)

                let undo1 = try await runUndo(scenario.history)
                assertExactError(undo1.error, is: .itemChangedSinceOperation(link), "\(desc) undo1")
                if case .itemChangedSinceOperation(let actualURL)? = undo1.error as? FileManagerError {
                    XCTAssertEqual(actualURL.lastPathComponent, "link", desc)
                }
                XCTAssertEqual(scenario.hooks.count("beforeVolumeUndoCopy"), 0, desc)
                XCTAssertEqual(try completeState(of: target.path), destBefore, desc)
                XCTAssertEqual(try completeState(of: dirA.path), dirABefore, desc)
                XCTAssertEqual(try completeState(of: dirB.path), dirBBefore, desc)
                assertCleanUndoRefusal(undo1, in: scenario.history, "\(desc) undo1")
                XCTAssertEqual(scenario.hooks.count("trash"), 0, desc)
                guard !hasFailed() else { return }

                try switchLink(to: dirA, "restore-to-dirA")
                let undo2 = try await runUndo(scenario.history)
                assertUndoSucceeded(undo2, expectedCompleted: [destItem], in: scenario.history, "\(desc) undo2")
                XCTAssertEqual(contents(realItem), originalContents, desc)
                XCTAssertEqual(try listedNames(atPath: target.path), [], desc)
                XCTAssertEqual(try listedNames(atPath: dirB.path), [], desc)
                XCTAssertEqual(scenario.hooks.count("beforeVolumeUndoCopy"), 1, desc)
                XCTAssertEqual(scenario.hooks.count("trash"), 0, desc)
                assertNoLoneAttributeFiles(in: [dirA, dirB, localRoot], desc)
            } catch is PreparationFailed {
                return
            } catch {
                XCTFail("\(desc): \(text(error))")
            }
        }
    }

    /// Space is checked for the sum of all items in Undo before the first change, and for a folder moved
    /// to the image. APFS is intentionally omitted and stays UNVERIFIED (fourteenth Audit point 5).
    func testVolumeMoveSpaceIsCheckedForAllOfUndoAndForTheTarget() async throws {
        let mib: UInt64 = 1_048_576
        let fileSize = Int(2 * mib)
        for volume in ["hfs", "exfat", "fat32"] {
            let prefix = "VOLUMEMOVE G4 R6 \(volume):"
            try await recordingValues(on: [volume], containing: [prefix]) {
                try await inChild(on: [volume], volume, limit: 60) { bases in
                    let desc = "\(volume) R6", initialFailures = testRun?.failureCount ?? 0
                    @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    let base = FileDropPlanner.physicalSystemAliasURL(bases[0])
                    let imageSource = base.appendingPathComponent("source")
                    let imageTarget = base.appendingPathComponent("target")
                    let fillerDir = base.appendingPathComponent("filler")
                    let fillerURL = fillerDir.appendingPathComponent("filler")
                    var fillerIdentity: FileObjectIdentity?
                    func removeFillerIfOurs() -> Bool {
                        guard let expected = fillerIdentity else { return true }
                        var info = stat()
                        guard lstat(fillerURL.path, &info) == 0 else { return errno == ENOENT }
                        guard (info.st_mode & S_IFMT) == S_IFREG, FileObjectIdentity(info) == expected else { return false }
                        let removed = unlink(fillerURL.path) == 0
                        if removed { fillerIdentity = nil }
                        return removed
                    }
                    defer { _ = removeFillerIfOurs() }

                    do {
                        let localRoot = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                        let localTarget = localRoot.appendingPathComponent("target")
                        let localPairSource = localRoot.appendingPathComponent("pair-source")
                        let localPair = localPairSource.appendingPathComponent("pair")
                        for folder in [imageSource, imageTarget, fillerDir, localTarget, localPairSource, localPair] {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                        }
                        let devImage = try FileObjectIdentity.capture(at: imageSource).device
                        let devLocal = try FileObjectIdentity.capture(at: localTarget).device
                        try requirePreparation(devImage != devLocal, desc, measured: "imageDev=\(devImage) localDev=\(devLocal)")

                        let sourceA = imageSource.appendingPathComponent("a")
                        let sourceB = imageSource.appendingPathComponent("b")
                        try randomData(fileSize).write(to: sourceA, options: .withoutOverwriting)
                        try randomData(fileSize).write(to: sourceB, options: .withoutOverwriting)
                        let hashA = contents(sourceA), hashB = contents(sourceB)

                        let scenario1 = VolumeMoveScenario()
                        let moveErr = await scenario1.error {
                            try await moveWithoutResolver([sourceA, sourceB], to: localTarget, using: scenario1)
                        }
                        XCTAssertNil(moveErr, "\(desc) move: \(text(moveErr))")
                        XCTAssertTrue(scenario1.history.canUndo, desc)
                        XCTAssertEqual(try listedNames(atPath: imageSource.path), [], desc)
                        XCTAssertEqual(scenario1.hooks.count("trash"), 0, desc)
                        guard !hasFailed() else { return }

                        let destA = localTarget.appendingPathComponent("a")
                        let destB = localTarget.appendingPathComponent("b")
                        XCTAssertEqual(contents(destA), hashA, desc)
                        XCTAssertEqual(contents(destB), hashB, desc)
                        guard !hasFailed() else { return }

                        let pairOne = localPair.appendingPathComponent("one")
                        let pairTwo = localPair.appendingPathComponent("two")
                        try randomData(fileSize).write(to: pairOne, options: .withoutOverwriting)
                        try randomData(fileSize).write(to: pairTwo, options: .withoutOverwriting)
                        let hashOne = contents(pairOne), hashTwo = contents(pairTwo)

                        let stats1 = try volumeStats(imageSource)
                        if stats1.free < 8 * mib || stats1.blockSize > mib {
                            recordMeasured("\(prefix) free1=\(stats1.free) f_bsize=\(stats1.blockSize) filler=none")
                            try requirePreparation(false, "\(desc) initial space",
                                                   measured: "free1=\(stats1.free) f_bsize=\(stats1.blockSize)")
                        }
                        let fillerSize = stats1.free - 4 * mib
                        let fd = open(fillerURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                        guard fd >= 0 else {
                            let code = errno
                            recordMeasured("\(prefix) free1=\(stats1.free) f_bsize=\(stats1.blockSize) open_errno=\(code)")
                            try requirePreparation(false, "\(desc) create filler", measured: "errno=\(code)")
                            return
                        }
                        var openFD = fd
                        defer { if openFD >= 0 { close(openFD) } }
                        func refreshFillerIdentity(_ descriptor: Int32) {
                            var info = stat()
                            if fstat(descriptor, &info) == 0 { fillerIdentity = FileObjectIdentity(info) }
                        }
                        refreshFillerIdentity(openFD)
                        let blockData = [UInt8](repeating: 0x46, count: Int(mib))
                        var remaining = fillerSize, writtenTotal: UInt64 = 0
                        while remaining > 0 {
                            let chunk = min(mib, remaining)
                            let beforeBlock = try volumeStats(fillerDir)
                            if beforeBlock.free < chunk || beforeBlock.free - chunk < 3 * mib {
                                refreshFillerIdentity(openFD)
                                close(openFD); openFD = -1
                                _ = removeFillerIfOurs()
                                recordMeasured("\(prefix) free1=\(stats1.free) filler_target=\(fillerSize) written=\(writtenTotal) free_before_block=\(beforeBlock.free) block=\(chunk)")
                                try requirePreparation(false, "\(desc) low space before block",
                                                       measured: "free=\(beforeBlock.free) block=\(chunk) written=\(writtenTotal)")
                            }
                            let written = blockData.withUnsafeBytes { Darwin.write(openFD, $0.baseAddress, Int(chunk)) }
                            if written != Int(chunk) {
                                let code = errno
                                refreshFillerIdentity(openFD)
                                close(openFD); openFD = -1
                                _ = removeFillerIfOurs()
                                recordMeasured("\(prefix) free1=\(stats1.free) filler_target=\(fillerSize) written=\(writtenTotal) write=\(written) errno=\(code)")
                                try requirePreparation(false, "\(desc) write filler",
                                                       measured: "written=\(written) expected=\(chunk) errno=\(code)")
                            }
                            writtenTotal += chunk
                            remaining -= chunk
                            refreshFillerIdentity(openFD)
                        }
                        if fsync(openFD) != 0 {
                            let code = errno
                            refreshFillerIdentity(openFD)
                            close(openFD); openFD = -1
                            _ = removeFillerIfOurs()
                            recordMeasured("\(prefix) free1=\(stats1.free) filler=\(fillerSize) fsync_errno=\(code)")
                            try requirePreparation(false, "\(desc) fsync filler", measured: "errno=\(code)")
                        }
                        refreshFillerIdentity(openFD)
                        close(openFD); openFD = -1

                        let free2Source = try volumeStats(imageSource).free
                        let free2Target = try volumeStats(imageTarget).free
                        let importantSource = importantCapacity(imageSource)
                        let importantTarget = importantCapacity(imageTarget)
                        let measuredSummary = "free1=\(stats1.free) filler=\(fillerSize) free2Source=\(free2Source) "
                            + "free2Target=\(free2Target) importantSource=\(importantSource.map(String.init) ?? "nil") "
                            + "importantTarget=\(importantTarget.map(String.init) ?? "nil")"
                        recordMeasured("\(prefix) \(measuredSummary)")
                        let limit5 = Int64(5 * mib)
                        let spaceReady = free2Source >= 3 * mib && free2Source < 5 * mib
                            && free2Target >= 3 * mib && free2Target < 5 * mib
                            && (importantSource == nil || importantSource! < limit5)
                            && (importantTarget == nil || importantTarget! < limit5)
                        try requirePreparation(spaceReady, "\(desc) space window", measured: measuredSummary)
                        let listedBeforeUndo = try [base, imageSource, imageTarget, fillerDir].map { try listedNames(atPath: $0.path) }

                        // Step 4: Undo refused because 2 MiB + 2 MiB + 1 MiB reserve > free2Source.
                        let localTargetBefore = try completeState(of: localTarget.path)
                        let undo1 = try await runUndo(scenario1.history)
                        assertExactError(undo1.error, is: .writeFailed(sourceB, ENOSPC), "\(desc) undo1")
                        XCTAssertEqual(scenario1.hooks.count("beforeVolumeUndoCopy"), 0, desc)
                        XCTAssertEqual(try completeState(of: localTarget.path), localTargetBefore, desc)
                        let baseAfterUndo = try listedNames(atPath: base.path)
                        XCTAssertEqual(baseAfterUndo, listedBeforeUndo[0], desc)
                        XCTAssertEqual(baseAfterUndo.filter { !$0.hasPrefix("._") }, ["filler", "source", "target"], desc)
                        XCTAssertEqual(try listedNames(atPath: imageSource.path), [], desc)
                        XCTAssertEqual(try listedNames(atPath: imageTarget.path), [], desc)
                        let fillerAfterUndo = try listedNames(atPath: fillerDir.path)
                        XCTAssertEqual(fillerAfterUndo, listedBeforeUndo[3], desc)
                        XCTAssertEqual(fillerAfterUndo.filter { !$0.hasPrefix("._") }, ["filler"], desc)
                        assertNoLoneAttributeFiles(in: [base], desc)
                        if volume == "hfs" {
                            XCTAssertEqual(baseAfterUndo, ["filler", "source", "target"], desc)
                            XCTAssertEqual(fillerAfterUndo, ["filler"], desc)
                        }
                        assertCleanUndoRefusal(undo1, in: scenario1.history, "\(desc) undo1")
                        XCTAssertEqual(scenario1.hooks.count("trash"), 0, desc)
                        guard !hasFailed() else { return }

                        // Step 5: Moving `pair` to the image is refused in `requireSpace` after `beforeVolumeCopy`.
                        let pairSourceBefore = try completeState(of: localPairSource.path)
                        let scenario2 = VolumeMoveScenario()
                        let pairErr = await scenario2.error {
                            try await moveWithoutResolver([localPair], to: imageTarget, using: scenario2)
                        }
                        assertExactError(pairErr, is: .writeFailed(imageTarget.appendingPathComponent("pair"), ENOSPC), "\(desc) pair")
                        XCTAssertEqual(scenario2.hooks.count("beforeVolumeCopy"), 1, desc)
                        XCTAssertEqual(try completeState(of: localPairSource.path), pairSourceBefore, desc)
                        XCTAssertEqual(contents(pairOne), hashOne, desc)
                        XCTAssertEqual(contents(pairTwo), hashTwo, desc)
                        XCTAssertEqual(try listedNames(atPath: imageTarget.path), [], desc)
                        XCTAssertFalse(scenario2.history.canUndo, desc)
                        XCTAssertEqual(scenario2.hooks.count("trash"), 0, desc)
                        guard !hasFailed() else { return }

                        // Step 6: Remove only our filler and succeed with the second Undo.
                        try requirePreparation(removeFillerIfOurs(), "\(desc) remove filler", measured: "unlink failed")
                        let clock = ContinuousClock(), start = clock.now
                        var free3 = try volumeStats(imageSource).free, polls = 1
                        while free3 < 5 * mib, clock.now - start < .seconds(10) {
                            try await Task.sleep(for: .milliseconds(100))
                            free3 = try volumeStats(imageSource).free
                            polls += 1
                        }
                        let waited = start.duration(to: clock.now).components
                        let waitedMs = waited.seconds * 1000 + waited.attoseconds / 1_000_000_000_000_000
                        recordMeasured("\(prefix) free3=\(free3) polls=\(polls) waitedMs=\(waitedMs)")
                        try requirePreparation(free3 >= 5 * mib, "\(desc) space after filler removal",
                                               measured: "free3=\(free3) polls=\(polls) waitedMs=\(waitedMs)")
                        let undo2 = try await runUndo(scenario1.history)
                        assertUndoSucceeded(undo2, expectedCompleted: [destB, destA], in: scenario1.history, "\(desc) undo2")
                        XCTAssertEqual(contents(sourceA), hashA, desc)
                        XCTAssertEqual(contents(sourceB), hashB, desc)
                        XCTAssertEqual(try listedNames(atPath: localTarget.path), [], desc)
                        XCTAssertEqual(scenario1.hooks.count("beforeVolumeUndoCopy"), 2, desc)
                        XCTAssertEqual(scenario1.hooks.count("trash"), 0, desc)
                        assertNoLoneAttributeFiles(in: [base, localRoot], desc)
                    } catch is PreparationFailed {
                        return
                    } catch {
                        XCTFail("\(desc): \(text(error))")
                    }
                }
            }
        }
    }

    /// Plans bytes up front for cross-volume items even when the first item is renamed on the target
    /// volume, and cancels a 4 MiB cross-volume copy inside the file in under 2 seconds.
    func testVolumeMovePlansBytesAndIsCancelledInsideAFile() async throws {
        let planBytes: Int64 = 65_536
        let cancelBytes: Int64 = 4 * 1_048_576
        for volume in ["apfs", "exfat"] {
            let prefix = "VOLUMEMOVE G4 R10 \(volume):"
            try await recordingValues(on: [volume], containing: [prefix]) {
                try await inChild(on: [volume], volume, limit: 60) { bases in
                    let desc = "\(volume) R10", initialFailures = testRun?.failureCount ?? 0
                    @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                    let base = FileDropPlanner.physicalSystemAliasURL(bases[0])
                    do {
                        // Case 1: Plan ([same on image, item on local APFS]).
                        let localPlan = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                        let localType = try volumeType(localPlan.path)
                        try requirePreparation(localType == "apfs", "\(desc) local volume", measured: "volumeType=\(localType)")
                        let imagePlanSource = base.appendingPathComponent("plan-source")
                        let imagePlanTarget = base.appendingPathComponent("plan-target")
                        try FileManager.default.createDirectory(at: imagePlanSource, withIntermediateDirectories: false)
                        try FileManager.default.createDirectory(at: imagePlanTarget, withIntermediateDirectories: false)
                        let devLocal = try FileObjectIdentity.capture(at: localPlan).device
                        let devImageSource = try FileObjectIdentity.capture(at: imagePlanSource).device
                        let devImage = try FileObjectIdentity.capture(at: imagePlanTarget).device
                        try requirePreparation(devLocal != devImage && devImageSource == devImage, "\(desc) plan devices",
                                               measured: "localDev=\(devLocal) imageSourceDev=\(devImageSource) imageDev=\(devImage)")

                        let sameURL = imagePlanSource.appendingPathComponent("same")
                        let itemURL = localPlan.appendingPathComponent("item")
                        try ExchangeItem.file.create(at: sameURL.path, "renamed-same")
                        try randomData(Int(planBytes)).write(to: itemURL, options: .withoutOverwriting)
                        let sameContents = contents(sameURL), itemContents = contents(itemURL)

                        let reports = ProgressLog()
                        let scenarioPlan = VolumeMoveScenario()
                        let planErr = await scenarioPlan.error {
                            try await moveWithoutResolver([sameURL, itemURL], to: imagePlanTarget, using: scenarioPlan) {
                                reports.add($0)
                            }
                        }
                        let all = reports.all
                        let firstText = all.first.map {
                            "\($0.completed)/\($0.total) bytes=\($0.completedBytes.map(String.init) ?? "nil")/\($0.totalBytes.map(String.init) ?? "nil")"
                        } ?? "missing"
                        let lastText = all.last.map {
                            "\($0.completed)/\($0.total) bytes=\($0.completedBytes.map(String.init) ?? "nil")/\($0.totalBytes.map(String.init) ?? "nil")"
                        } ?? "missing"
                        recordMeasured("\(prefix) plan count=\(all.count) first=(\(firstText)) last=(\(lastText))")

                        XCTAssertNil(planErr, "\(desc) plan: \(text(planErr))")
                        if let first = all.first {
                            XCTAssertEqual(first.completed, 1, "\(desc) plan first")
                            XCTAssertEqual(first.total, 2, "\(desc) plan first")
                            XCTAssertEqual(first.completedBytes, 0, "\(desc) plan first")
                            XCTAssertEqual(first.totalBytes, planBytes, "\(desc) plan first")
                        } else {
                            XCTFail("\(desc) plan: no progress reports")
                        }
                        var previousBytes: Int64 = 0
                        for report in all {
                            XCTAssertEqual(report.total, 2, "\(desc) plan total")
                            XCTAssertEqual(report.totalBytes, planBytes, "\(desc) plan totalBytes")
                            if let bytes = report.completedBytes {
                                XCTAssertGreaterThanOrEqual(bytes, previousBytes, "\(desc) plan monotonic")
                                XCTAssertLessThanOrEqual(bytes, planBytes, "\(desc) plan bound")
                                previousBytes = bytes
                            } else {
                                XCTFail("\(desc) plan: missing completedBytes")
                            }
                        }
                        if let last = all.last {
                            XCTAssertEqual(last.completed, 2, "\(desc) plan last")
                            XCTAssertEqual(last.total, 2, "\(desc) plan last")
                            XCTAssertEqual(last.completedBytes, planBytes, "\(desc) plan last")
                            XCTAssertEqual(last.totalBytes, planBytes, "\(desc) plan last")
                        }
                        XCTAssertEqual(contents(imagePlanTarget.appendingPathComponent("same")), sameContents, desc)
                        XCTAssertEqual(contents(imagePlanTarget.appendingPathComponent("item")), itemContents, desc)
                        XCTAssertEqual(try listedNames(atPath: imagePlanSource.path), [], desc)
                        XCTAssertEqual(try listedNames(atPath: localPlan.path), [], desc)
                        XCTAssertTrue(scenarioPlan.history.canUndo, desc)
                        XCTAssertEqual(scenarioPlan.hooks.count("trash"), 0, desc)
                        assertNoLoneAttributeFiles(in: [imagePlanSource, imagePlanTarget, localPlan], desc)
                        guard !hasFailed() else { return }

                        // Case 2: Cancellation inside a 4 MiB file.
                        let localCancel = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                        let imageCancelTarget = base.appendingPathComponent("cancel-target")
                        try FileManager.default.createDirectory(at: imageCancelTarget, withIntermediateDirectories: false)
                        let devCancel = try FileObjectIdentity.capture(at: localCancel).device
                        let devCancelTarget = try FileObjectIdentity.capture(at: imageCancelTarget).device
                        try requirePreparation(devCancel != devCancelTarget, "\(desc) cancel devices",
                                               measured: "localDev=\(devCancel) imageDev=\(devCancelTarget)")
                        let cancelItem = localCancel.appendingPathComponent("item")
                        let targetItem = imageCancelTarget.appendingPathComponent("item")
                        try randomData(Int(cancelBytes)).write(to: cancelItem, options: .withoutOverwriting)
                        let sourceBefore = try completeState(of: localCancel.path)

                        let scenarioCancel = VolumeMoveScenario()
                        let relay = TaskCancellationRelay(), cancelled = OnceFlag(), probe = CancelProbe()
                        let sourceID = try FileObjectIdentity.capture(at: cancelItem)
                        let targetID = try FileObjectIdentity.capture(at: imageCancelTarget)
                        let operations = scenarioCancel.operations
                        let task = Task {
                            try await operations.moveAsync(
                                [cancelItem], to: imageCancelTarget,
                                expectedSourceIdentities: [sourceID], expectedTargetIdentity: targetID,
                                progress: { report in
                                    if let total = report.totalBytes { probe.recordTotal(total) }
                                    guard let bytes = report.completedBytes else { return }
                                    probe.recordBytes(bytes)
                                    if bytes > 0, bytes < cancelBytes, cancelled.claim() {
                                        var info = stat()
                                        let ok = lstat(targetItem.path, &info) == 0
                                        probe.recordCancel(
                                            bytes: bytes, copySize: ok ? Int64(info.st_size) : nil,
                                            copyErrno: ok ? nil : errno,
                                            uptimeNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
                                        relay.cancel()
                                    }
                                })
                        }
                        relay.install(task)
                        defer { relay.cancel() }
                        let cancelErr: Error?
                        do { try await task.value; cancelErr = nil } catch { cancelErr = error }
                        let endNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        let snap = probe.snapshot()
                        let elapsedNs = snap.cancelUptimeNs.map { endNs >= $0 ? endNs - $0 : UInt64.max }
                        let elapsedMs = elapsedNs.map { $0 / 1_000_000 }
                        let copySizeText = snap.copySize.map(String.init)
                            ?? snap.copyErrno.map { "errno(\($0))" } ?? "missing"
                        recordMeasured(
                            "\(prefix) cancel total=\(snap.totalBytes.map(String.init) ?? "missing") "
                            + "at_cancel=\(snap.cancelBytes.map(String.init) ?? "missing") "
                            + "copy_size=\(copySizeText) "
                            + "max_bytes=\(snap.maxBytes.map(String.init) ?? "missing") "
                            + "elapsed_ms=\(elapsedMs.map(String.init) ?? "missing")")

                        XCTAssertTrue(cancelled.isClaimed, "\(desc) cancel: no report inside 0..<\(cancelBytes)")
                        XCTAssertTrue(cancelErr is CancellationError, "\(desc) cancel: \(text(cancelErr))")
                        if let elapsedNs {
                            XCTAssertLessThan(elapsedNs, 2_000_000_000, "\(desc) cancel elapsed_ns=\(elapsedNs)")
                        } else {
                            XCTFail("\(desc) cancel: missing elapsed time")
                        }
                        if let copySize = snap.copySize {
                            XCTAssertGreaterThan(copySize, 0, "\(desc) cancel copy_size")
                            XCTAssertLessThan(copySize, cancelBytes, "\(desc) cancel copy_size")
                        } else {
                            XCTFail("\(desc) cancel: missing copy size (\(copySizeText))")
                        }
                        XCTAssertTrue(snap.allBytes.allSatisfy { $0 < cancelBytes }, "\(desc) cancel bytes=\(snap.allBytes)")
                        XCTAssertEqual(try listedNames(atPath: imageCancelTarget.path), [], desc)
                        XCTAssertEqual(try completeState(of: localCancel.path), sourceBefore, desc)
                        XCTAssertFalse(scenarioCancel.history.canUndo, desc)
                        XCTAssertEqual(scenarioCancel.hooks.count("trash"), 0, desc)
                        assertNoLoneAttributeFiles(in: [localCancel, imageCancelTarget], desc)
                    } catch is PreparationFailed {
                        return
                    } catch {
                        XCTFail("\(desc): \(text(error))")
                    }
                }
            }
        }
    }

    /// Refuses ordinary `._*` names in both directions on exFAT and FAT32 without leaving a lone `._*`
    /// or creating anything on the image. A really lone `._lone` stays UNVERIFIED (fourteenth Audit point 3).
    func testVolumeMoveRefusesAttributeFileNamesOnExFATAndFAT() async throws {
        let mib: Int64 = 1_048_576
        for volume in fat {
            try await inChild(on: [volume], volume, limit: 60) { bases in
                let desc = "\(volume) R11", initialFailures = testRun?.failureCount ?? 0
                @MainActor func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > initialFailures }
                let base = FileDropPlanner.physicalSystemAliasURL(bases[0])
                do {
                    let probeLocal = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                    let localType = try volumeType(probeLocal.path)
                    let devLocal = try FileObjectIdentity.capture(at: probeLocal).device
                    let devImage = try FileObjectIdentity.capture(at: base).device
                    try requirePreparation(
                        localType == "apfs" && devLocal != devImage, desc,
                        measured: "localType=\(localType) localDev=\(devLocal) imageDev=\(devImage)")

                    // Cases 1 and 2: from the image to the local disk.
                    for caseNumber in [1, 2] {
                        let label = "\(desc) case\(caseNumber)"
                        let imageRoot = base.appendingPathComponent("case-\(caseNumber)")
                        let sourceContainer = caseNumber == 1 ? imageRoot : imageRoot.appendingPathComponent("folder")
                        let localTarget = FileDropPlanner.physicalSystemAliasURL(try temporarySource().appendingPathComponent("target"))
                        try FileManager.default.createDirectory(at: sourceContainer, withIntermediateDirectories: true)
                        try FileManager.default.createDirectory(at: localTarget, withIntermediateDirectories: false)
                        let caseDev = try FileObjectIdentity.capture(at: localTarget).device
                        try requirePreparation(caseDev != devImage, label, measured: "localDev=\(caseDev) imageDev=\(devImage)")

                        let itemData = Data("ordinary item".utf8), attrData = Data("my notes".utf8)
                        let itemURL = sourceContainer.appendingPathComponent("item")
                        let attrURL = sourceContainer.appendingPathComponent("._item")
                        try itemData.write(to: itemURL, options: .withoutOverwriting)
                        try attrData.write(to: attrURL)

                        let listedBefore = try listedNames(atPath: sourceContainer.path)
                        let itemRead = try Data(contentsOf: itemURL), attrRead = try Data(contentsOf: attrURL)
                        try requirePreparation(
                            listedBefore == ["._item", "item"] && itemRead == itemData && attrRead == attrData, label,
                            measured: "listed=\(listedBefore) itemBytes=\(itemRead.count) attrBytes=\(attrRead.count)")

                        let itemInfoBefore = try lstatInfo(itemURL.path)
                        let attrInfoBefore = try lstatInfo(attrURL.path)
                        let rootListedBefore = try listedNames(atPath: imageRoot.path)

                        let scenario = VolumeMoveScenario()
                        scenario.hooks.event = { event, _, _ in
                            if event == "beforeVolumeCopy" { throw Injected() }
                        }
                        let movedSource = caseNumber == 1 ? itemURL : sourceContainer
                        let error = await scenario.error {
                            try await moveWithoutResolver([movedSource], to: localTarget, using: scenario)
                        }
                        assertExactError(error, is: .unsupportedItem(attrURL), label)
                        XCTAssertEqual(scenario.hooks.count("beforeVolumeCopy"), 0, label)
                        XCTAssertEqual(try listedNames(atPath: imageRoot.path), rootListedBefore, label)
                        XCTAssertEqual(try listedNames(atPath: sourceContainer.path), listedBefore, label)
                        XCTAssertEqual(try Data(contentsOf: itemURL), itemData, label)
                        XCTAssertEqual(try Data(contentsOf: attrURL), attrData, label)
                        let itemInfoAfter = try lstatInfo(itemURL.path), attrInfoAfter = try lstatInfo(attrURL.path)
                        XCTAssertEqual(itemInfoAfter.st_size, itemInfoBefore.st_size, label)
                        XCTAssertEqual(FileObjectIdentity(itemInfoAfter), FileObjectIdentity(itemInfoBefore), label)
                        XCTAssertEqual(attrInfoAfter.st_size, attrInfoBefore.st_size, label)
                        XCTAssertEqual(FileObjectIdentity(attrInfoAfter), FileObjectIdentity(attrInfoBefore), label)
                        XCTAssertEqual(try listedNames(atPath: localTarget.path), [], label)
                        XCTAssertFalse(scenario.history.canUndo, label)
                        XCTAssertEqual(scenario.hooks.count("trash"), 0, label)
                        assertNoLoneAttributeFiles(in: [imageRoot, localTarget], label)
                        guard !hasFailed() else { return }
                    }

                    // Cases 3 and 4: from the local disk to the image (sparse file prevents creation on bug).
                    for caseNumber in [3, 4] {
                        let label = "\(desc) case\(caseNumber)"
                        let localRoot = FileDropPlanner.physicalSystemAliasURL(try temporarySource())
                        let sourceContainer = caseNumber == 3 ? localRoot : localRoot.appendingPathComponent("folder")
                        let imageTarget = base.appendingPathComponent("case-\(caseNumber)")
                        try FileManager.default.createDirectory(at: sourceContainer, withIntermediateDirectories: true)
                        try FileManager.default.createDirectory(at: imageTarget, withIntermediateDirectories: false)
                        let caseDev = try FileObjectIdentity.capture(at: localRoot).device
                        try requirePreparation(caseDev != devImage, label, measured: "localDev=\(caseDev) imageDev=\(devImage)")

                        let targetStats = try volumeStats(imageTarget)
                        let sparseSize = Int64(targetStats.capacity) + 2 * mib
                        let smallData = Data("small notes".utf8)
                        let notesURL = sourceContainer.appendingPathComponent("notes")
                        let attrURL = sourceContainer.appendingPathComponent("._notes")
                        let sparseURL = caseNumber == 3 ? attrURL : notesURL
                        let smallURL = caseNumber == 3 ? notesURL : attrURL

                        func createSparseFile(at url: URL, size: Int64) throws {
                            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
                            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                            defer { close(fd) }
                            guard ftruncate(fd, off_t(size)) == 0 else {
                                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                            }
                        }
                        // Always create `notes` first so a lone `._notes` never exists.
                        if caseNumber == 3 {
                            try smallData.write(to: notesURL, options: .withoutOverwriting)
                            try createSparseFile(at: attrURL, size: sparseSize)
                        } else {
                            try createSparseFile(at: notesURL, size: sparseSize)
                            try smallData.write(to: attrURL, options: .withoutOverwriting)
                        }

                        let sparseInfo = try lstatInfo(sparseURL.path)
                        let allocatedBytes = Int64(sparseInfo.st_blocks) * 512
                        let targetFree = try volumeStats(imageTarget).free
                        let targetImportant = importantCapacity(imageTarget)
                        let listedBefore = try listedNames(atPath: sourceContainer.path)
                        let smallRead = try Data(contentsOf: smallURL)
                        let prepOK = Int64(sparseInfo.st_size) == sparseSize
                            && sparseInfo.st_blocks >= 0 && allocatedBytes < mib
                            && targetFree < UInt64(sparseSize)
                            && (targetImportant == nil || targetImportant! < sparseSize)
                            && listedBefore == ["._notes", "notes"]
                            && smallRead == smallData
                        try requirePreparation(
                            prepOK, label,
                            measured: "size=\(sparseInfo.st_size) expected=\(sparseSize) alloc=\(allocatedBytes) "
                                + "free=\(targetFree) important=\(targetImportant.map(String.init) ?? "nil") listed=\(listedBefore)")

                        let rootStateBefore = VerifiedTree.State(try lstatInfo(localRoot.path))
                        let containerStateBefore = VerifiedTree.State(try lstatInfo(sourceContainer.path))
                        let notesStateBefore = VerifiedTree.State(try lstatInfo(notesURL.path))
                        let attrStateBefore = VerifiedTree.State(try lstatInfo(attrURL.path))
                        let rootListedBefore = try listedNames(atPath: localRoot.path)

                        let scenario = VolumeMoveScenario()
                        let movedSource = caseNumber == 3 ? attrURL : sourceContainer
                        let error = await scenario.error {
                            try await moveWithoutResolver([movedSource], to: imageTarget, using: scenario)
                        }
                        assertExactError(error, is: .unsupportedItem(attrURL), label)
                        XCTAssertEqual(scenario.hooks.count("beforeVolumeCopy"), 1, label)
                        XCTAssertEqual(try listedNames(atPath: imageTarget.path), [], label)
                        XCTAssertFalse(scenario.history.canUndo, label)
                        XCTAssertEqual(try listedNames(atPath: localRoot.path), rootListedBefore, label)
                        XCTAssertEqual(try listedNames(atPath: sourceContainer.path), listedBefore, label)
                        XCTAssertEqual(VerifiedTree.State(try lstatInfo(localRoot.path)), rootStateBefore, label)
                        XCTAssertEqual(VerifiedTree.State(try lstatInfo(sourceContainer.path)), containerStateBefore, label)
                        XCTAssertEqual(VerifiedTree.State(try lstatInfo(notesURL.path)), notesStateBefore, label)
                        XCTAssertEqual(VerifiedTree.State(try lstatInfo(attrURL.path)), attrStateBefore, label)
                        XCTAssertEqual(try Data(contentsOf: smallURL), smallData, label)
                        XCTAssertEqual(scenario.hooks.count("trash"), 0, label)
                        assertNoLoneAttributeFiles(in: [localRoot, imageTarget], label)
                        guard !hasFailed() else { return }
                    }
                } catch is PreparationFailed {
                    return
                } catch {
                    XCTFail("\(desc): \(text(error))")
                }
            }
        }
    }

    @MainActor
    private final class VolumeMoveScenario {
        let history: OperationHistory
        let hooks: MoveHooks
        let operations: SafeFileOperations

        init() {
            let history = OperationHistory(), hooks = MoveHooks()
            self.history = history
            self.hooks = hooks
            let calls = FileOperationCalls(trash: { _ in
                _ = hooks.next("trash")
                throw Injected()
            })
            operations = SafeFileOperations(history: history, copyFault: { event, source, destination in
                _ = hooks.next(event)
                try hooks.event(event, source, destination)
            }, calls: calls)
        }

        func error(_ body: () async throws -> Void) async -> Error? {
            do { try await body(); return nil } catch { return error }
        }
    }

    private enum ExpectedFileManagerError {
        case moveFailed(URL, Int32)
        case writeFailed(URL, Int32)
        case itemChangedSinceOperation(URL)
        case unsupportedItem(URL)
    }

    private struct PreparationFailed: Error {}

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [FileOperationProgress] = []
        var all: [FileOperationProgress] { lock.withLock { entries } }
        func add(_ report: FileOperationProgress) { lock.withLock { entries.append(report) } }
    }

    private final class CancelProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var total: Int64?
        private var cancelBytes: Int64?
        private var copySize: Int64?
        private var copyErrno: Int32?
        private var cancelUptimeNs: UInt64?
        private var maxBytes: Int64?
        private var allBytes: [Int64] = []

        func recordTotal(_ value: Int64) { lock.withLock { total = value } }
        func recordBytes(_ value: Int64) {
            lock.withLock {
                allBytes.append(value)
                maxBytes = max(maxBytes ?? value, value)
            }
        }
        func recordCancel(bytes: Int64, copySize: Int64?, copyErrno: Int32?, uptimeNs: UInt64) {
            lock.withLock {
                cancelBytes = bytes
                self.copySize = copySize
                self.copyErrno = copyErrno
                cancelUptimeNs = uptimeNs
            }
        }
        func snapshot() -> (totalBytes: Int64?, cancelBytes: Int64?, copySize: Int64?, copyErrno: Int32?,
                            cancelUptimeNs: UInt64?, maxBytes: Int64?, allBytes: [Int64]) {
            lock.withLock { (total, cancelBytes, copySize, copyErrno, cancelUptimeNs, maxBytes, allBytes) }
        }
    }

    private func moveWithoutResolver(
        _ sources: [URL], to target: URL, using scenario: VolumeMoveScenario,
        progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }
    ) async throws {
        try await scenario.operations.moveAsync(
            sources, to: target,
            expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
            expectedTargetIdentity: try FileObjectIdentity.capture(at: target),
            progress: progress)
    }

    private func assertCleanUndoRefusal(
        _ result: (item: UndoItem, error: Error?, progress: UndoProgress),
        in history: OperationHistory, _ description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let isClean = result.progress.completed.isEmpty
            && result.progress.attempted == nil && !result.progress.legacyStarted
        XCTAssertEqual(result.progress.completed, [], description, file: file, line: line)
        XCTAssertNil(result.progress.attempted, description, file: file, line: line)
        XCTAssertFalse(result.progress.legacyStarted, description, file: file, line: line)
        guard isClean else { return }
        history.restoreUndo(result.item)
        XCTAssertTrue(history.canUndo, description, file: file, line: line)
    }

    private func assertUndoSucceeded(
        _ result: (item: UndoItem, error: Error?, progress: UndoProgress),
        expectedCompleted: [URL], in history: OperationHistory, _ description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertNil(result.error, "\(description): \(text(result.error))", file: file, line: line)
        XCTAssertNil(result.progress.attempted, description, file: file, line: line)
        XCTAssertFalse(result.progress.legacyStarted, description, file: file, line: line)
        XCTAssertEqual(result.progress.completed.map(physicalPath), expectedCompleted.map(physicalPath),
                       description, file: file, line: line)
        XCTAssertFalse(history.canUndo, description, file: file, line: line)
    }

    private func assertExactError(
        _ error: Error?, is expected: ExpectedFileManagerError, _ description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        if error is LocalCopyExecutionFailure {
            XCTFail("\(description): unexpected LocalCopyExecutionFailure: \(text(error))", file: file, line: line)
            return
        }
        guard let actual = error as? FileManagerError else {
            XCTFail("\(description): expected FileManagerError, got \(text(error))", file: file, line: line)
            return
        }
        switch (actual, expected) {
        case (.moveFailed(let actualURL, let actualCode), .moveFailed(let expectedURL, let expectedCode)):
            XCTAssertEqual(actualCode, expectedCode, description, file: file, line: line)
            XCTAssertEqual(physicalPath(actualURL), physicalPath(expectedURL), description, file: file, line: line)
        case (.writeFailed(let actualURL, let actualCode), .writeFailed(let expectedURL, let expectedCode)):
            XCTAssertEqual(actualCode, expectedCode, description, file: file, line: line)
            XCTAssertEqual(physicalPath(actualURL), physicalPath(expectedURL), description, file: file, line: line)
        case (.itemChangedSinceOperation(let actualURL), .itemChangedSinceOperation(let expectedURL)):
            XCTAssertEqual(physicalPath(actualURL), physicalPath(expectedURL), description, file: file, line: line)
        case (.unsupportedItem(let actualURL), .unsupportedItem(let expectedURL)):
            XCTAssertEqual(physicalPath(actualURL), physicalPath(expectedURL), description, file: file, line: line)
        default:
            XCTFail("\(description): unexpected FileManagerError \(actual)", file: file, line: line)
        }
    }

    private func requirePreparation(
        _ condition: Bool, _ description: String, measured: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard condition else {
            XCTFail("preparation failed: \(description): \(measured)", file: file, line: line)
            throw PreparationFailed()
        }
    }

    private func lstatInfo(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info
    }

    private func volumeStats(_ folder: URL) throws -> (free: UInt64, capacity: UInt64, blockSize: UInt64) {
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let bsize = UInt64(volume.f_bsize)
        return (UInt64(volume.f_bavail) * bsize, UInt64(volume.f_blocks) * bsize, bsize)
    }

    private func importantCapacity(_ folder: URL) -> Int64? {
        // Always read from a new URL because URL caches resource values.
        try? URL(fileURLWithPath: folder.path)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private enum VolumeMoveCaseMode { case free, replace, keepBoth }

    private struct VolumeMoveCase {
        let label: String, mode: VolumeMoveCaseMode
        let sourceKind: ExchangeItem, targetKind: ExchangeItem?
        let sourceName: String, targetName: String, accented: Bool
    }

    private func verifyVolumeMoveAndUndo(
        _ item: VolumeMoveCase, from: MoveFixture, to: MoveFixture, fromIsFAT: Bool, toIsFAT: Bool,
        beforeRemove: (@Sendable () -> Void)? = nil, beforeUndo: (@MainActor () -> Void)? = nil,
        afterUndo: (@MainActor () -> Void)? = nil, _ description: String
    ) async throws {
        let sourceDevice = try FileObjectIdentity.capture(at: from.url("source")).device
        let targetDevice = try FileObjectIdentity.capture(at: to.url("target")).device
        let failuresBefore = testRun?.failureCount ?? 0
        XCTAssertNotEqual(sourceDevice, targetDevice, description)
        let anyFAT = fromIsFAT || toIsFAT
        let copyDetail: TreeDetail = anyFAT ? .contents : .copied
        let originalDetail: TreeDetail = toIsFAT ? .contents : .removal
        let untouchedTargetDetail: TreeDetail = toIsFAT ? .contents : .exact
        let hasAccentedChildren = item.sourceKind == .folder && item.accented

        let sourceURL = URL(exactPath: from.root.path + "/source/" + item.sourceName)
        let targetOriginalURL = URL(exactPath: to.root.path + "/target/" + item.targetName)
        let destName = item.mode == .keepBoth ? "item (2)" : item.targetName
        let destURL = URL(exactPath: to.root.path + "/target/" + destName)
        let trashedURL = URL(exactPath: to.root.path + "/trash/" + item.targetName)

        try from.put("source/" + item.sourceName, item.sourceKind, "moved")
        if hasAccentedChildren { try addAccentedChildren(to: sourceURL) }
        if let targetKind = item.targetKind { try to.put("target/" + item.targetName, targetKind, "original") }

        let sourceBefore = try treeState(sourceURL.path, copyDetail, skipsAttributeFiles: anyFAT, decomposesNames: true)
        let originalBefore: [String: String]? = item.targetKind == nil ? nil : try treeState(
            targetOriginalURL.path, item.mode == .keepBoth ? untouchedTargetDetail : originalDetail,
            skipsAttributeFiles: toIsFAT, decomposesNames: true)
        let untouchedIdentityBefore: FileObjectIdentity? = item.mode == .keepBoth
            ? try FileObjectIdentity.capture(at: targetOriginalURL) : nil

        let removals = RemoveCallLog()
        let operations = loggedOperations(for: to, removals: removals, beforeRemove: beforeRemove)
        let questions = MoveQuestions(item.mode == .free ? [] : [item.mode == .replace ? .replace : .keepBoth])
        var results: [CopyItemResult]?
        let moveError = await to.error {
            results = try await moveWithIdentities([sourceURL], to: to, using: operations, questions: questions)
        }
        XCTAssertNil(moveError, "\(description) move: \(text(moveError))")
        if let results, moveError == nil {
            let expectedOutcome: CopyItemResult.Outcome = item.mode == .free ? .moved : (item.mode == .replace ? .replaced : .keptBoth)
            let expectedAsked = item.mode == .free ? []
                : [[physicalPath(sourceURL), physicalPath(to.url("target").appendingPathComponent(item.sourceName))]]
            XCTAssertEqual(questions.asked, expectedAsked, description)
            XCTAssertEqual(results.map(\.outcome), [expectedOutcome], description)
            XCTAssertEqual(results.map { physicalPath($0.source) }, [physicalPath(sourceURL)], description)
            XCTAssertEqual(results.map { physicalPath($0.destination) }, [physicalPath(destURL)], description)
            XCTAssertEqual(to.hooks.count("trash") + from.hooks.count("trash"), item.mode == .replace ? 1 : 0, description)
            XCTAssertTrue(to.history.canUndo, description)
            XCTAssertEqual(try from.state(exactNames: false).keys.sorted(), [], description)
            let expectedToKeys: [String] = switch item.mode {
            case .free: ["target/\(item.sourceName)"]
            case .replace: ["target/\(item.targetName)", "trash/\(item.targetName)"]
            case .keepBoth: ["target/item", "target/item (2)"]
            }
            XCTAssertEqual(try to.state(exactNames: false).keys.sorted(), expectedToKeys, description)
            XCTAssertEqual(try treeState(destURL.path, copyDetail, skipsAttributeFiles: anyFAT, decomposesNames: true),
                           sourceBefore, description)
            if item.mode == .replace {
                XCTAssertEqual(try treeState(trashedURL.path, originalDetail, skipsAttributeFiles: toIsFAT, decomposesNames: true),
                               originalBefore, description)
            } else if item.mode == .keepBoth {
                XCTAssertEqual(try treeState(targetOriginalURL.path, untouchedTargetDetail, skipsAttributeFiles: toIsFAT, decomposesNames: true),
                               originalBefore, description)
                if toIsFAT {
                    XCTAssertEqual(try FileObjectIdentity.capture(at: targetOriginalURL), untouchedIdentityBefore, description)
                }
            }
            let hasStagingCopy = item.mode == .replace && toIsFAT && (item.sourceKind == .file || item.sourceKind == .emptyFile)
            assertRemovals(removals, on: sourceDevice,
                           expected: expectedRemovalEntries(for: item.sourceKind, rootName: item.sourceName,
                                                            hasAccentedChildren: hasAccentedChildren),
                           isFAT: fromIsFAT, unorderedChildren: hasAccentedChildren, description)
            assertRemovals(removals, on: targetDevice, expected: hasStagingCopy ? [(item.targetName, Int32(0))] : [],
                           isFAT: toIsFAT, description)
            assertNoOtherDeviceRemovals(removals, allowed: [sourceDevice, targetDevice], description)

            // On exFAT and FAT32, a failed check ends the case before Undo.
            guard !anyFAT || (testRun?.failureCount ?? 0) == failuresBefore else {
                return assertNoLoneAttributeFiles(in: [from.root, to.root], description)
            }
            let movedBeforeUndo = try treeState(destURL.path, copyDetail, skipsAttributeFiles: anyFAT, decomposesNames: true)
            let originalBeforeUndo: [String: String]? = item.mode == .free ? nil : try treeState(
                (item.mode == .replace ? trashedURL : targetOriginalURL).path,
                item.mode == .keepBoth ? untouchedTargetDetail : originalDetail,
                skipsAttributeFiles: toIsFAT, decomposesNames: true)
            removals.clear()
            beforeUndo?()
            let trashCountBeforeUndo = to.hooks.count("trash") + from.hooks.count("trash")

            let (_, undoError, progress) = try await runUndo(to.history)
            afterUndo?()
            XCTAssertNil(undoError, "\(description) undo: \(text(undoError))")
            if undoError == nil {
                XCTAssertEqual(progress.completed.map(physicalPath), [physicalPath(destURL)], description)
                XCTAssertNil(progress.attempted, description)
                XCTAssertFalse(progress.legacyStarted, description)
                XCTAssertFalse(to.history.canUndo, description)
                XCTAssertEqual(to.hooks.count("trash") + from.hooks.count("trash"), trashCountBeforeUndo, description)
                XCTAssertEqual(try from.state(exactNames: false).keys.sorted(), ["source/\(item.sourceName)"], description)
                XCTAssertEqual(try to.state(exactNames: false).keys.sorted(),
                               item.mode == .free ? [] : ["target/\(item.targetName)"], description)
                try assertNoHiddenOrTrash(in: to, description)
                if item.mode == .free { XCTAssertEqual(try listedNames(atPath: to.url("target").path), [], description) }
                let sourceAfterUndo = try treeState(sourceURL.path, copyDetail, skipsAttributeFiles: anyFAT, decomposesNames: true)
                XCTAssertEqual(sourceAfterUndo, sourceBefore, description)
                XCTAssertEqual(sourceAfterUndo, movedBeforeUndo, description)
                if item.mode == .replace {
                    let origAfterUndo = try treeState(targetOriginalURL.path, originalDetail, skipsAttributeFiles: toIsFAT, decomposesNames: true)
                    XCTAssertEqual(origAfterUndo, originalBefore, description)
                    XCTAssertEqual(origAfterUndo, originalBeforeUndo, description)
                } else if item.mode == .keepBoth {
                    let origAfterUndo = try treeState(targetOriginalURL.path, untouchedTargetDetail, skipsAttributeFiles: toIsFAT, decomposesNames: true)
                    XCTAssertEqual(origAfterUndo, originalBefore, description)
                    XCTAssertEqual(origAfterUndo, originalBeforeUndo, description)
                    if toIsFAT {
                        XCTAssertEqual(try FileObjectIdentity.capture(at: targetOriginalURL), untouchedIdentityBefore, description)
                    }
                }
                let undoRootName = item.mode == .replace ? "copy" : destName
                assertRemovals(removals, on: sourceDevice, expected: [], isFAT: fromIsFAT, description)
                assertRemovals(removals, on: targetDevice,
                               expected: expectedRemovalEntries(for: item.sourceKind, rootName: undoRootName,
                                                                hasAccentedChildren: hasAccentedChildren),
                               isFAT: toIsFAT, unorderedChildren: hasAccentedChildren, description)
                assertNoOtherDeviceRemovals(removals, allowed: [sourceDevice, targetDevice], description)
            }
        }
        assertNoLoneAttributeFiles(in: [from.root, to.root], description)
    }

    private func recordReadings(prefix: String, kind: String, first: ReadingSnapshot?, second: ReadingSnapshot?, third: ReadingSnapshot) {
        for (readingIndex, snapshot) in [(1, first), (2, second), (3, Optional(third))] {
            guard let snapshot else {
                recordMeasured("\(prefix) \(kind) reading=\(readingIndex) missing")
                continue
            }
            let dtText = readingIndex == 1 ? "" : first.map {
                " dt_ms=\(snapshot.uptimeNs >= $0.uptimeNs ? (snapshot.uptimeNs - $0.uptimeNs) / 1_000_000 : 0)"
            } ?? " dt_ms=missing"
            for sample in snapshot.samples {
                if sample.code != 0 {
                    recordMeasured("\(prefix) \(kind) reading=\(readingIndex) item=\(sample.label) missing(errno=\(sample.code))\(dtText)")
                } else {
                    recordMeasured("\(prefix) \(kind) reading=\(readingIndex) item=\(sample.label) dev=\(sample.device) ino=\(sample.inode) size=\(sample.size) mtime=\(sample.mtimeSec).\(sample.mtimeNsec) ctime=\(sample.ctimeSec).\(sample.ctimeNsec)\(dtText)")
                }
            }
        }
    }

    private enum VolumeMoveNames {
        static let composed = "žluťoučký kůň".precomposedStringWithCanonicalMapping
        static let decomposed = "žluťoučký kůň".decomposedStringWithCanonicalMapping
        static let extraComposed = "příliš".precomposedStringWithCanonicalMapping
        static let extraDecomposed = "úroveň".decomposedStringWithCanonicalMapping
    }

    private struct RemoveCall {
        let device: dev_t, inode: ino_t, name: String, flags: Int32, code: Int32
    }

    private final class RemoveCallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [RemoveCall] = []
        private var statErrors: [String] = []
        var all: [RemoveCall] { lock.withLock { entries } }
        var statFailures: [String] { lock.withLock { statErrors } }
        func add(_ entry: RemoveCall) { lock.withLock { entries.append(entry) } }
        func addStatFailure(_ text: String) { lock.withLock { statErrors.append(text) } }
        func clear() { lock.withLock { entries = []; statErrors = [] } }
    }

    private struct StatSample: Sendable {
        let label: String, code: Int32, mode: mode_t, device: dev_t, inode: ino_t, size: off_t
        let mtimeSec: Int, mtimeNsec: Int, ctimeSec: Int, ctimeNsec: Int
    }

    private struct ReadingSnapshot: Sendable {
        let uptimeNs: UInt64
        let samples: [StatSample]
    }

    private final class UndoMeasurement: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = false
        private var firstReading: ReadingSnapshot?
        private var secondReading: ReadingSnapshot?
        var isArmed: Bool { lock.withLock { armed } }
        var first: ReadingSnapshot? { lock.withLock { firstReading } }
        var second: ReadingSnapshot? { lock.withLock { secondReading } }
        func arm() { lock.withLock { armed = true } }
        func setFirst(_ value: ReadingSnapshot) { lock.withLock { firstReading = value } }
        func setSecond(_ value: ReadingSnapshot) { lock.withLock { secondReading = value } }
    }

    nonisolated private static func readStatSnapshot(targets: [(label: String, path: String)]) -> ReadingSnapshot {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let samples = targets.map { target -> StatSample in
            var info = stat()
            if lstat(target.path, &info) == 0 {
                return StatSample(label: target.label, code: 0, mode: info.st_mode, device: info.st_dev,
                                  inode: info.st_ino, size: info.st_size,
                                  mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec,
                                  ctimeSec: info.st_ctimespec.tv_sec, ctimeNsec: info.st_ctimespec.tv_nsec)
            }
            return StatSample(label: target.label, code: errno, mode: 0, device: 0, inode: 0, size: 0,
                              mtimeSec: 0, mtimeNsec: 0, ctimeSec: 0, ctimeNsec: 0)
        }
        return ReadingSnapshot(uptimeNs: now, samples: samples)
    }

    private func assertSamplesMatch(_ first: [StatSample], _ second: [StatSample], _ description: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(first.count, second.count, description, file: file, line: line)
        for (a, b) in zip(first, second) {
            let label = "\(description) \(a.label)"
            XCTAssertEqual(a.label, b.label, label, file: file, line: line)
            XCTAssertEqual(a.code, 0, label, file: file, line: line)
            XCTAssertEqual(b.code, 0, label, file: file, line: line)
            guard a.code == 0, b.code == 0 else { continue }
            XCTAssertEqual(a.device, b.device, label, file: file, line: line)
            XCTAssertEqual(a.size, b.size, label, file: file, line: line)
            XCTAssertEqual(a.mtimeSec, b.mtimeSec, label, file: file, line: line)
            XCTAssertEqual(a.mtimeNsec, b.mtimeNsec, label, file: file, line: line)
            XCTAssertEqual(a.ctimeSec, b.ctimeSec, label, file: file, line: line)
            XCTAssertEqual(a.ctimeNsec, b.ctimeNsec, label, file: file, line: line)
            let isEmptyFile = (a.mode & S_IFMT) == S_IFREG && a.size == 0 && b.size == 0
            if !isEmptyFile { XCTAssertEqual(a.inode, b.inode, label, file: file, line: line) }
        }
    }

    private func runUndo(_ history: OperationHistory) async throws -> (item: UndoItem, error: Error?, progress: UndoProgress) {
        let item = try history.takeUndo()
        let progress = UndoProgress(paths: item.paths, total: item.total, publish: { _, _ in })
        let worker = Task.detached { () -> Error? in
            do {
                try Task.checkCancellation()
                try item.action(progress)
                return nil
            } catch {
                return error
            }
        }
        let error = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        return (item, error, progress)
    }

    private func loggedOperations(for fixture: MoveFixture, removals: RemoveCallLog,
                                  beforeRemove: (@Sendable () -> Void)? = nil) -> SafeFileOperations {
        let hooks = fixture.hooks, defaultCalls = FileOperationCalls()
        var calls = fixture.calls
        calls.remove = { folder, name, flags in
            beforeRemove?()
            var info = stat()
            let hasStat = fstat(folder, &info) == 0
            if !hasStat { removals.addStatFailure("fstat-\(errno) \(name)") }
            let code = defaultCalls.remove(folder, name, flags)
            if hasStat {
                removals.add(RemoveCall(device: info.st_dev, inode: info.st_ino, name: name, flags: flags, code: code))
            }
            return code
        }
        return SafeFileOperations(history: fixture.history, copyFault: { event, source, destination in
            _ = hooks.next(event)
            try hooks.event(event, source, destination)
        }, calls: calls)
    }

    private func assertRemovals(_ log: RemoveCallLog, on device: dev_t, expected: [(name: String, flags: Int32)],
                                isFAT: Bool, unorderedChildren: Bool = false, _ description: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(log.statFailures, [], description, file: file, line: line)
        let entries = log.all
        var succeeded: [(name: String, flags: Int32)] = []
        var index = 0
        while index < entries.count {
            let call = entries[index]
            guard call.device == device else {
                index += 1
                continue
            }
            if call.code == 0 {
                succeeded.append((call.name, call.flags))
                index += 1
            } else if isFAT, call.code == ENOENT, !call.name.allSatisfy(\.isASCII), index + 1 < entries.count {
                let next = entries[index + 1]
                if next.device == call.device, next.inode == call.inode, next.flags == call.flags,
                   next.code == 0, next.name == call.name, !next.name.utf8.elementsEqual(call.name.utf8) {
                    succeeded.append((next.name, next.flags))
                    index += 2
                } else {
                    XCTFail("\(description): unexpected failed remove \(call.name) flags=\(call.flags) code=\(call.code)",
                            file: file, line: line)
                    index += 1
                }
            } else {
                XCTFail("\(description): unexpected failed remove \(call.name) flags=\(call.flags) code=\(call.code)",
                        file: file, line: line)
                index += 1
            }
        }
        if unorderedChildren, !expected.isEmpty {
            XCTAssertEqual(succeeded.count, expected.count, "\(description): \(succeeded)", file: file, line: line)
            guard succeeded.count == expected.count else { return }
            XCTAssertEqual(succeeded.last?.name, expected.last?.name, description, file: file, line: line)
            XCTAssertEqual(succeeded.last?.flags, expected.last?.flags, description, file: file, line: line)
            let actualRest = succeeded.dropLast().map { "\($0.name.decomposedStringWithCanonicalMapping) \($0.flags)" }.sorted()
            let expectedRest = expected.dropLast().map { "\($0.name.decomposedStringWithCanonicalMapping) \($0.flags)" }.sorted()
            XCTAssertEqual(actualRest, expectedRest, description, file: file, line: line)
        } else {
            XCTAssertEqual(succeeded.map { "\($0.name) \($0.flags)" }, expected.map { "\($0.name) \($0.flags)" },
                           description, file: file, line: line)
        }
    }

    private func assertNoOtherDeviceRemovals(_ log: RemoveCallLog, allowed: Set<dev_t>, _ description: String,
                                             file: StaticString = #filePath, line: UInt = #line) {
        let other = log.all.filter { !allowed.contains($0.device) }
        XCTAssertTrue(other.isEmpty, "\(description): unexpected device removals \(other)", file: file, line: line)
    }

    private func expectedRemovalEntries(for kind: ExchangeItem, rootName: String,
                                        hasAccentedChildren: Bool) -> [(name: String, flags: Int32)] {
        guard kind == .folder else { return [(rootName, 0)] }
        var items: [(name: String, flags: Int32)] = [("child", 0), ("empty", 0), ("link", 0)]
        if hasAccentedChildren {
            items += [(VolumeMoveNames.extraComposed, 0), (VolumeMoveNames.extraDecomposed, 0)]
        }
        items.append((rootName, AT_REMOVEDIR))
        return items
    }

    private func moveMode(for volume: String) -> MoveMode {
        fat.contains(volume) ? .copying : (volume == "hfs" ? .noExchange : .real)
    }

    private func makeVolumePair(imageBase: URL, imageVolume: String, toImage: Bool, _ description: String) throws -> (
        from: MoveFixture, to: MoveFixture, sourceDevice: dev_t, targetDevice: dev_t, fromIsFAT: Bool, toIsFAT: Bool
    ) {
        let image = try MoveFixture(in: imageBase, .real, like: moveMode(for: imageVolume))
        let local = try MoveFixture(in: try temporarySource(), .real)
        let (from, to) = toImage ? (local, image) : (image, local)
        let sourceDevice = try FileObjectIdentity.capture(at: from.url("source")).device
        let targetDevice = try FileObjectIdentity.capture(at: to.url("target")).device
        XCTAssertNotEqual(sourceDevice, targetDevice, description)
        let imageIsFAT = fat.contains(imageVolume)
        return (from, to, sourceDevice, targetDevice, !toImage && imageIsFAT, toImage && imageIsFAT)
    }

    private func moveWithIdentities(_ sources: [URL], to fixture: MoveFixture, using operations: SafeFileOperations,
                                    questions: MoveQuestions) async throws -> [CopyItemResult] {
        try await operations.moveAsync(
            sources, to: fixture.url("target"),
            expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
            expectedTargetIdentity: try FileObjectIdentity.capture(at: fixture.url("target")),
            progress: { _ in }, resolveConflict: questions.resolver)
    }

    private func addAccentedChildren(to folder: URL) throws {
        try ExchangeItem.emptyFile.create(at: folder.path + "/" + VolumeMoveNames.extraComposed, "composed")
        try ExchangeItem.emptyFile.create(at: folder.path + "/" + VolumeMoveNames.extraDecomposed, "decomposed")
    }

    private func assertNoHiddenOrTrash(in fixture: MoveFixture, _ description: String,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        let hidden = try listedNames(atPath: fixture.url("target").path).filter { $0.hasPrefix(".range-commander-recovery-") }
        XCTAssertEqual(hidden, [], description, file: file, line: line)
        XCTAssertEqual(try listedNames(atPath: fixture.url("trash").path), [], description, file: file, line: line)
    }

    private struct Direction {
        let from: URL, to: URL
        let isToVolume: Bool
        let description: String
        /// Call it between two trees, because nothing else may run on exFAT and FAT after a failure.
        let requireNoFailure: () throws -> Void
    }

    /// Runs both directions, each one in its own new folders. An error does not stop the other
    /// direction, except on exFAT and FAT, where more work after a failure could hang.
    private func inBothDirections(on volume: String, _ body: (Direction) throws -> Void) async throws {
        try await inChild(on: volume) { base in
            let local = URL(exactPath: physicalPath(try temporarySource()))
            let other = URL(exactPath: physicalPath(base))
            let isFAT = fat.contains(volume), failures = testRun?.failureCount ?? 0
            func hasFailed() -> Bool { (testRun?.failureCount ?? 0) > failures }
            for isToVolume in [true, false] {
                let name = isToVolume ? "to" : "from", description = "\(volume), \(name) the volume"
                var isStopped = false
                do {
                    let folders = try [local, other].map { parent in
                        let folder = URL(exactPath: parent.path + "/" + name)
                        guard mkdir(folder.path, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        return folder
                    }
                    let from = folders[isToVolume ? 0 : 1], to = folders[isToVolume ? 1 : 0]
                    let devices = try [from, to].map { try FileObjectIdentity.capture(at: $0).device }
                    guard devices[0] != devices[1] else { throw POSIXError(.EXDEV) }
                    try body(Direction(from: from, to: to, isToVolume: isToVolume, description: description) {
                        if isFAT, hasFailed() { throw Injected() }
                    })
                } catch {
                    isStopped = true
                    XCTFail("\(description): \(text(error)), \(error.localizedDescription)")
                }
                if isFAT, isStopped || hasFailed() {
                    return XCTFail("\(description) failed, so nothing else runs on this volume. The rest is UNVERIFIED.")
                }
            }
        }
    }

    /// Runs in a new folder on the volume, in a killable process that removes the folder at its end.
    /// After a crash or the time limit, this names what is left before the volume is emptied.
    private func inChild(on volume: String, _ body: (URL) async throws -> Void) async throws {
        let mount = try mountPoint(volume), base = mount.appendingPathComponent("RCCopyFailure")
        if !isKillableChild { try resetVolume(mount) }
        try await inKillableProcess(volume, limit: 30) {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            defer { removeFixture(base) }
            try await body(base)
        }
        guard !isKillableChild else { return }
        if PathOccupancy.check(base) != .free {
            XCTFail("\(volume): the test left its folder on the volume with \(Result { try completeState(of: base.path) })")
        }
        try resetVolume(mount)
    }

    /// Prints what the only child started by `body` added to its own file.
    private func recordingValues(on volumes: [String], containing required: [String],
                                 _ body: () async throws -> Void) async throws {
        for volume in volumes { _ = try mountPoint(volume) }
        guard !isKillableChild else { return try await body() }
        let file = try temporarySource().appendingPathComponent("values.txt"), failures = testRun?.failureCount ?? 0
        guard setenv("RC_MEASURED_VALUES", file.path, 1) == 0 else { throw POSIXError(.EINVAL) }
        defer {
            unsetenv("RC_MEASURED_VALUES")
            unlink(file.path)
        }
        try await body()
        guard (testRun?.failureCount ?? 0) == failures else { return }
        let values = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        print(values)
        XCTAssertFalse(values.isEmpty, "\(volumes): no values")
        for text in required { XCTAssertTrue(values.contains(text), "\(volumes): no \(text)") }
    }

    /// Runs in new folders on all given volumes, in a killable process that removes every folder it created.
    private func inChild(on volumes: [String], _ scenario: String, limit: TimeInterval = 30,
                         _ body: ([URL]) async throws -> Void) async throws {
        let mounts = try volumes.map { try mountPoint($0) }
        let bases = mounts.map { $0.appendingPathComponent("RCCopyFailure") }
        if !isKillableChild {
            for mount in mounts { try resetVolume(mount) }
        }
        try await inKillableProcess(scenario, limit: limit) {
            var created: [URL] = []
            defer { for base in created { removeFixture(base) } }
            for base in bases {
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
                created.append(base)
            }
            try await body(bases)
        }
        guard !isKillableChild else { return }
        for (volume, base) in zip(volumes, bases) where PathOccupancy.check(base) != .free {
            XCTFail("\(volume): the test left its folder on the volume with \(Result { try completeState(of: base.path) })")
        }
        for mount in mounts { try resetVolume(mount) }
    }

    /// Checks every folder below `folders` without following links: every `._X` must have `X` in the same folder.
    private func assertNoLoneAttributeFiles(in folders: [URL], _ description: String,
                                            file: StaticString = #filePath, line: UInt = #line) {
        func visit(_ path: String) {
            let names: [String]
            do { names = try listedNames(atPath: path) } catch {
                XCTFail("\(description): cannot list \(path): \(error)", file: file, line: line)
                return
            }
            let nameSet = Set(names)
            for name in names {
                if name.hasPrefix("._") {
                    let owner = String(name.dropFirst(2))
                    XCTAssertTrue(!owner.isEmpty && nameSet.contains(owner),
                                  "\(description): lone attribute file \(path)/\(name)", file: file, line: line)
                }
                let child = path + "/" + name
                var info = stat()
                guard lstat(child, &info) == 0 else {
                    XCTFail("\(description): cannot stat \(child): \(errno)", file: file, line: line)
                    continue
                }
                if (info.st_mode & S_IFMT) == S_IFDIR { visit(child) }
            }
        }
        for folder in folders { visit(folder.path) }
    }

    private final class RemovalLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(device: dev_t, entry: String)] = []
        var all: [(device: dev_t, entry: String)] { lock.withLock { entries } }
        func add(device: dev_t, entry: String) { lock.withLock { entries.append((device, entry)) } }
        func clear() { lock.withLock { entries = [] } }
    }

    private func freeSpace(_ directory: URL) throws -> Int {
        var volume = statfs()
        guard statfs(directory.path, &volume) == 0 else { throw POSIXError(.EIO) }
        return Int(volume.f_bavail) * Int(volume.f_bsize)
    }

    private func collision(_ error: Error?) -> URL? {
        guard case .destinationExists(let url) = error as? FTPConnectionError else { return nil }
        return url.standardizedFileURL
    }

    private func taskError(_ task: Task<Void, Error>) async -> Error? {
        do { try await task.value; return nil } catch { return error }
    }
}

// MARK: - Scenarios shared by APFS and the disk images

@MainActor
private func verifyReplaceAndUndo(in base: URL, _ old: ExchangeItem, _ new: ExchangeItem, names: [String],
                                  swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    for (index, name) in names.enumerated() {
        let f = try ExchangeFixture(in: base.appendingPathComponent("\(index)"), old, new, name: name)
        let description = "\(base.deletingLastPathComponent().lastPathComponent) \(old) → \(new) \(index)"
        defer { f.renameAccentedItems(name) }
        let original = contents(f.item), replacement = contents(f.newItem), history = OperationHistory()
        let failure = try await f.replace(history: history, swap: swap)
        XCTAssertNil(failure, "\(description): \(failure?.localizedDescription ?? "")")
        guard failure == nil else { continue }
        XCTAssertEqual(contents(f.item), replacement, description)
        XCTAssertEqual(contents(f.trash.appendingPathComponent(name)), original, description)
        XCTAssertEqual(visibleNames(f.target).count, 1, "\(description) left \(visibleNames(f.target))")
        XCTAssertNoThrow(try history.undo(), description)
        XCTAssertEqual(contents(f.item), original, description)
        XCTAssertEqual(visibleNames(f.target).count, 1, "\(description) left \(visibleNames(f.target))")
        XCTAssertEqual(visibleNames(f.trash), [], description)
    }
}

/// A name in another letter case leads to the same item. An exchange keeps the name in the target.
@MainActor
private func verifyLetterCase(in base: URL,
                              swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    guard pathconf(base.path, _PC_CASE_SENSITIVE) == 0 else { throw XCTSkip("The volume is case-sensitive") }
    let accented = "Žluť item"
    for (index, name) in ["Item", accented.precomposedStringWithCanonicalMapping,
                          accented.decomposedStringWithCanonicalMapping].enumerated() {
        for fails in [false, true] {
            let f = try ExchangeFixture(in: base.appendingPathComponent("\(index) \(fails)"), .file, .file, name: name)
            let description = "\(base.deletingLastPathComponent().lastPathComponent) \(index), fails: \(fails)"
            let other = name.replacingOccurrences(of: "tem", with: "TEM")
            XCTAssertEqual(rename(f.source.path + "/" + name, f.source.path + "/new"), 0)
            XCTAssertEqual(rename(f.source.path + "/new", f.source.path + "/" + other), 0)
            defer { for form in [name, other] { f.renameAccentedItems(form) } }
            let original = contents(f.item), history = OperationHistory()
            let failure = try await f.replace([other], history: history, swap: swap) { event, _, _ in
                if fails, event == "publishStarting" { throw Injected() }
            }
            XCTAssertEqual(failure?.disposition, fails ? .clean : nil, "\(description): \(failure?.localizedDescription ?? "")")
            XCTAssertEqual(visibleNames(f.target), [name], description)
            if !fails {
                XCTAssertNoThrow(try history.undo(), description)
                XCTAssertEqual(visibleNames(f.target), [name], description)
            }
            XCTAssertEqual(contents(f.item), original, description)
        }
    }
}

/// Cancels, or fails with an injected error, at one exact point.
@MainActor
private func verifyInterruption(in base: URL, _ kind: ExchangeItem, at point: String,
                                swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    for cancels in [true, false] where cancels || point != "originalSetAside" {
        let f = try ExchangeFixture(in: base.appendingPathComponent("\(cancels)"), kind, kind == .emptyFile ? .file : kind)
        let original = contents(f.item), history = OperationHistory(), once = OnceFlag()
        let failure = try await f.replace(history: history, swap: swap) { event, _, _ in
            guard event == point, once.claim() else { return }
            guard cancels else { throw Injected() }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let description = "\(kind) \(point) cancelled: \(cancels): \(failure?.localizedDescription ?? "no error")"
        XCTAssertTrue(once.isClaimed, description)
        XCTAssertEqual(failure?.disposition, .clean, description)
        XCTAssertEqual(failure?.affectedPaths, [], description)
        XCTAssertEqual(failure?.wasCancellation, cancels, description)
        XCTAssertEqual(contents(f.item), original, description)
        XCTAssertEqual(f.hidden, [], description)
        XCTAssertEqual(visibleNames(f.trash), [], description)
        XCTAssertFalse(history.canUndo)
    }
}

/// Another app takes the name at one exact point.
@MainActor
private func verifyForeign(_ foreign: ForeignFile, in base: URL, _ kind: ExchangeItem, at point: String,
                           swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    let f = try ExchangeFixture(in: base, kind, kind)
    let original = contents(f.item), item = f.item, root = f.root, once = OnceFlag()
    let failure = try await f.replace(swap: swap) { event, _, _ in
        if point.hasPrefix("return"), event == "publishStarting" { throw Injected() }
        guard event == point, once.claim() else { return }
        foreign.put(at: item, root: root)
        if point == "publishPlaced" { withUnsafeCurrentTask { $0?.cancel() } }
    }
    let description = "\(kind) \(foreign) \(point): \(failure?.localizedDescription ?? "no error")"
    XCTAssertTrue(once.isClaimed, description)
    XCTAssertEqual(contents(item), foreignContents, description)
    assertReported(failure, original, description)
    XCTAssertEqual(visibleNames(f.trash), [], description)
}

@MainActor
private func verifyForeignDuringUndo(in base: URL,
                                     swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    for (index, point) in ["copySetAside", "copySetAside", "returnStarting", "returnStarting"].enumerated() {
        let foreign = ForeignFile.allCases[index % 2], description = "\(point) \(foreign)"
        let f = try ExchangeFixture(in: base.appendingPathComponent("\(index)"), .file, .file)
        let original = contents(f.item), replacement = contents(f.newItem), item = f.item, root = f.root
        // Without this error, the copy counts as set aside and only the next step fails.
        let fault: FileOperationFault = { event, _, _ in
            guard event == point else { return }
            foreign.put(at: item, root: root)
            if event == "copySetAside" { throw Injected() }
        }
        let history = OperationHistory()
        let failure = try await f.replace(history: history, swap: swap, fault: fault)
        XCTAssertNil(failure, failure?.localizedDescription ?? "")
        XCTAssertThrowsError(try history.undo()) { error in
            // The original is still in the Trash and the copy is in its hidden folder.
            assertReported(error as? LocalCopyExecutionFailure, original, "\(description): \(error)")
            assertReported(error as? LocalCopyExecutionFailure, replacement, "\(description): \(error)")
        }
        XCTAssertEqual(contents(item), foreignContents, description)

        // The same during a rollback, where the original is still in its hidden folder.
        let g = try ExchangeFixture(in: base.appendingPathComponent("rollback \(index)"), .file, .file)
        let rolledBack = contents(g.item), replaced = g.item, folder = g.root
        let rollback = try await g.replace(swap: swap, trashFailsAfter: 0) { event, _, _ in
            guard event == point else { return }
            foreign.put(at: replaced, root: folder)
            if event == "copySetAside" { throw Injected() }
        }
        assertReported(rollback, rolledBack, "rollback \(description): \(rollback?.localizedDescription ?? "no error")")
        XCTAssertEqual(contents(replaced), foreignContents, "rollback \(description)")
    }
    // Without a foreign item, a failed return puts the copy back.
    let f = try ExchangeFixture(in: base.appendingPathComponent("returned"), .file, .file)
    let original = contents(f.item), replacement = contents(f.newItem), history = OperationHistory()
    let failure = try await f.replace(history: history, swap: swap) { event, _, _ in
        if event == "returnStarting" { throw Injected() }
    }
    XCTAssertNil(failure, failure?.localizedDescription ?? "")
    XCTAssertThrowsError(try history.undo()) { assertReported($0 as? LocalCopyExecutionFailure, original, "\($0)") }
    XCTAssertEqual(contents(f.item), replacement)
    XCTAssertEqual(f.hidden, [])
}

/// The Trash fails for one of two items, so the first original can already be there.
@MainActor
private func verifyTrashFailure(in base: URL, after trashed: Int,
                                swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }) async throws {
    let f = try ExchangeFixture(in: base.appendingPathComponent("\(trashed)"), .emptyFile, .file)
    for folder in [f.source, f.target] {
        try Data("second in \(folder.lastPathComponent)".utf8).write(to: folder.appendingPathComponent("second"))
    }
    let items = ["item", "second"].map { f.target.appendingPathComponent($0) }
    let originals = items.map(contents), history = OperationHistory(), calls = EventLog()
    let failure = try await f.replace(["item", "second"], history: history, swap: swap, trashFailsAfter: trashed) { event, a, b in
        if event == "publishPlaced" { calls.record(event, a, b) }
    }
    XCTAssertEqual(calls.names.count, 2, failure?.localizedDescription ?? "no error")
    XCTAssertEqual(failure?.message, Injected().localizedDescription)
    XCTAssertEqual(failure?.disposition, .clean, failure?.localizedDescription ?? "no error")
    XCTAssertEqual(items.map(contents), originals)
    XCTAssertEqual(f.hidden, [])
    XCTAssertEqual(visibleNames(f.trash), [])
    XCTAssertFalse(history.canUndo)
}

/// One of the reported paths must have the expected contents right now.
private func assertReported(_ failure: LocalCopyExecutionFailure?, _ expected: String, _ description: String,
                            file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(failure?.disposition, .rollbackFailed, description, file: file, line: line)
    XCTAssertEqual(failure?.wasCancellation, false, description, file: file, line: line)
    XCTAssertEqual(CompletedTransferOutcome.resolve(error: failure, isCancelling: true), .failed, file: file, line: line)
    guard let path = failure?.affectedPaths.first(where: { contents($0) == expected }) else {
        return XCTFail("No reported path has the item: \(description)", file: file, line: line)
    }
    XCTAssertTrue(failure?.localizedDescription.contains(path.path) == true, description, file: file, line: line)
}

// MARK: - Support

struct Injected: Error {}

let foreignContents = contentsDescription(Data("foreign".utf8))

enum ExchangeItem: String, CaseIterable {
    case file, emptyFile, folder, large, link

    func create(at path: String, _ text: String) throws {
        func write(_ data: Data, _ path: String) throws {
            // POSIX calls keep the exact bytes of a name. Foundation may convert them.
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            defer { close(descriptor) }
            let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            guard written == data.count, setxattr(path, "com.example.range-commander", text, text.utf8.count, 0, 0) == 0 else {
                throw POSIXError(.EIO)
            }
        }
        switch self {
        case .file: try write(Data(text.utf8), path)
        case .emptyFile: try write(Data(), path)
        case .large: try write(randomData(3 * 1_024 * 1_024), path)
        case .link: guard symlink(text == "original" ? "." : "./.", path) == 0 else { throw POSIXError(.EIO) }
        case .folder:
            guard mkdir(path, 0o755) == 0, symlink("child", path + "/link") == 0 else { throw POSIXError(.EIO) }
            try write(Data(text.utf8), path + "/child")
            try write(Data(), path + "/empty")
        }
    }
}

/// A foreign file that appears in two different ways: a new one, or another one renamed there.
private enum ForeignFile: CaseIterable {
    case created, renamed

    func put(at url: URL, root: URL, text: String = "foreign") {
        let path = self == .created ? url.path : root.appendingPathComponent("foreign-\(UUID())").path
        if self == .created, unlink(path) != 0 { try? FileManager.default.removeItem(atPath: path) }
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        XCTAssertGreaterThanOrEqual(descriptor, 0, "\(path): \(String(cString: strerror(errno)))")
        XCTAssertEqual(write(descriptor, text, text.utf8.count), text.utf8.count)
        close(descriptor)
        if self == .renamed { XCTAssertEqual(rename(path, url.path), 0, String(cString: strerror(errno))) }
    }
}

/// All folders are on the tested volume. `operations` is the only way to run a copy here, and it
/// always has its own Trash, so a test cannot reach the real one by leaving something out.
@MainActor
private final class ExchangeFixture {
    let root: URL, target: URL, trash: URL, item: URL, newItem: URL
    var source: URL

    init(in base: URL, _ old: ExchangeItem, _ new: ExchangeItem, name: String = "item") throws {
        root = FileDropPlanner.physicalSystemAliasURL(base)
        source = root.appendingPathComponent("source")
        target = root.appendingPathComponent("target")
        trash = root.appendingPathComponent("test-trash")
        for folder in [source, target, trash] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        item = target.appendingPathComponent(name)
        newItem = source.appendingPathComponent(name)
        try old.create(at: target.path + "/" + name, "original")
        try new.create(at: source.path + "/" + name, "replacement")
    }

    func operations(_ history: OperationHistory,
                    swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) },
                    trashFailsAfter limit: Int = .max, fault: FileOperationFault? = nil) -> SafeFileOperations {
        let trash = trash, count = EventLog()
        return SafeFileOperations(history: history, copyFault: fault, calls: FileOperationCalls(swap: swap, trash: { item in
            guard count.names.count < limit else { throw Injected() }
            count.record("trash", item, item)
            // Foundation looks up the item in the same way as the real Trash.
            let trashed = trash.appendingPathComponent(item.lastPathComponent)
            try FileManager.default.moveItem(at: item, to: trashed)
            return trashed
        }))
    }

    /// Returns the failure, or nil if every item was replaced.
    func replace(_ names: [String]? = nil, history: OperationHistory? = nil,
                 swap: @escaping @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) },
                 trashFailsAfter limit: Int = .max, fault: FileOperationFault? = nil) async throws -> LocalCopyExecutionFailure? {
        let sources = (names ?? [newItem.lastPathComponent]).map { source.appendingPathComponent($0) }
        let operations = operations(history ?? OperationHistory(), swap: swap, trashFailsAfter: limit, fault: fault)
        let identities = try sources.map { try FileObjectIdentity.capture(at: $0) }
        do {
            // F5 uses the identity-bound call, which does not accept links.
            let results: [CopyItemResult]
            if identities.contains(where: { $0.kind == mode_t(S_IFLNK) }) {
                results = try await operations.copyAsync(sources, to: target, progress: { _ in },
                                                         resolveConflict: { _, _ in .init(choice: .replace) })
            } else {
                results = try await operations.copyAsync(
                    sources, to: target, expectedSourceIdentities: identities,
                    expectedTargetIdentity: try FileObjectIdentity.capture(at: target),
                    progress: { _ in }, resolveConflict: { _, _ in .init(choice: .replace) })
            }
            XCTAssertEqual(results.map(\.outcome), sources.map { _ in .replaced })
            return nil
        } catch let failure as LocalCopyExecutionFailure {
            return failure
        }
    }

    /// exFAT and FAT may refuse to remove an item by another form of its name.
    func renameAccentedItems(_ name: String) {
        for folder in [source, target, trash] {
            for form in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping] {
                _ = rename(folder.path + "/" + form, folder.path + "/removable")
            }
        }
    }

    var hidden: [String] { visibleNames(target).filter { $0.hasPrefix(".") } }
}

/// Moves "item" from a local folder to a folder on a volume, and nothing may change. Its Trash moves
/// nothing: it only records the call and fails, so a test cannot reach the real one.
@MainActor
private final class VolumeMove {
    let source: URL, target: URL, item: URL
    let steps = MoveHooks(), relay = TaskCancellationRelay()
    private let history = OperationHistory()
    private var before: [String: String] = [:]

    init(from local: URL, to volume: URL) throws {
        source = FileDropPlanner.physicalSystemAliasURL(local).appendingPathComponent("source")
        target = FileDropPlanner.physicalSystemAliasURL(volume).appendingPathComponent("target")
        item = source.appendingPathComponent("item")
        for folder in [source, target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        XCTAssertNotEqual(try FileObjectIdentity.capture(at: source).device, try FileObjectIdentity.capture(at: target).device)
    }

    /// Uses the call with identities, but without a resolver. Returns the error, or nil if the item was
    /// moved. `relay` cancels the task.
    func run(progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in }) async throws -> Error? {
        before = try completeState(of: source.path)
        let identities = (try FileObjectIdentity.capture(at: item), try FileObjectIdentity.capture(at: target))
        let steps = steps, item = item, target = target
        let operations = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { _ in
            _ = steps.next("trash")
            throw Injected()
        }))
        let task = Task {
            try await operations.moveAsync([item], to: target, expectedSourceIdentities: [identities.0],
                                           expectedTargetIdentity: identities.1, progress: progress)
        }
        relay.install(task)
        do { try await task.value; return nil } catch { return error }
    }

    /// Each check runs even if another one fails or cannot be done.
    func assertNothingChanged(_ description: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try completeState(of: source.path), before, "The source changed: \(description)", file: file, line: line)
        XCTAssertEqual(try completeState(of: target.path), [:], "The target is not empty: \(description)", file: file, line: line)
        XCTAssertEqual(steps.count("trash"), 0, "The Trash was called: \(description)", file: file, line: line)
        XCTAssertFalse(history.canUndo, "There is an Undo: \(description)", file: file, line: line)
    }
}

/// Every item below a folder by its exact name, even "._" files, with its contents, mode, flags and identity.
private func completeState(of folder: String) throws -> [String: String] {
    var result: [String: String] = [:]
    for name in try listedNames(atPath: folder) {
        let item = URL(exactPath: folder + "/" + name)
        var info = stat()
        guard lstat(item.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        result[name] = "\(contents(item)) mode \(String(info.st_mode, radix: 8)) flags \(info.st_flags) \(FileObjectIdentity(info))"
        guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
        for (child, state) in try completeState(of: item.path) { result[name + "/" + child] = state }
    }
    return result
}

/// Unlocks a file or makes a folder writable, but only this exact item, and never follows a link.
/// The item may be missing. Any other error fails the test.
private func makeRemovable(_ path: String) {
    var info = stat(), code: Int32 = lstat(path, &info) == 0 ? 0 : errno
    if code == ENOENT { return }
    if code == 0, info.st_flags & UInt32(UF_IMMUTABLE) != 0 { code = lchflags(path, 0) == 0 ? 0 : errno }
    if code == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_mode & S_IWUSR == 0 {
        code = chmod(path, 0o755) == 0 ? 0 : errno
    }
    XCTAssertEqual(code, 0, "\(path) may be left behind: \(String(cString: strerror(code)))")
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var names: [String] { lock.withLock { events } }
    func record(_ event: String, _: URL, _: URL) { lock.withLock { events.append(event) } }
}

/// Sorted names without "._" attribute files of exFAT and FAT.
private func visibleNames(_ directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? ["unreadable"])
        .filter { !$0.hasPrefix("._") }.sorted()
}

private func contentsDescription(_ data: Data) -> String { "\(data.count) \(SHA256.hash(data: data))" }

/// Contents and the test attribute of an item and everything below it.
func contents(_ url: URL) -> String {
    var info = stat(), value = [UInt8](repeating: 0, count: 64)
    guard lstat(url.path, &info) == 0 else { return "missing" }
    let length = getxattr(url.path, "com.example.range-commander", &value, value.count, 0, XATTR_NOFOLLOW)
    let attribute = length > 0 ? " " + String(decoding: value.prefix(length), as: UTF8.self) : ""
    switch info.st_mode & S_IFMT {
    case S_IFDIR: return visibleNames(url).map { "\($0): \(contents(url.appendingPathComponent($0)))" }.joined(separator: "\n")
    case S_IFLNK: return "link " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "unreadable")
    default: return ((try? Data(contentsOf: url)).map(contentsDescription) ?? "unreadable") + attribute
    }
}

/// Writes until the volume is full. The filler only has to use the space.
private func fillDisk(_ filler: URL) {
    try? FileManager.default.createDirectory(at: filler, withIntermediateDirectories: false)
    for (index, size) in [1_024 * 1_024, 4_096, 512].enumerated() {
        let descriptor = open(filler.appendingPathComponent("\(index)").path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return }
        let block = [UInt8](repeating: 0x46, count: size)
        // The limit is far above the size of every test image.
        var remaining = 128 * 1_024 * 1_024 / size
        while remaining > 0, write(descriptor, block, size) == size { remaining -= 1 }
        _ = fsync(descriptor)
        close(descriptor)
    }
}

enum Download: CaseIterable {
    case sftp, ftp

    /// SFTP runs its own writer. FTP runs completely against the local test server.
    func run(_ payload: Data, to destination: URL, quarantine: FileQuarantineSource = .test,
             hook: FileOperationFault? = nil) async throws {
        switch self {
        case .sftp:
            _ = try await SFTPDownloadWriter.write(to: destination, quarantine: quarantine, hook: hook) { offset, length in
                payload.dropFirst(Int(offset)).prefix(Int(length))
            }
        case .ftp:
            let server = try FTPTestServer(payload: payload)
            defer { server.stop() }
            try server.start()
            let location = try RemoteLocation(scheme: .ftps, host: "127.0.0.1", port: server.port)
            let service = FTPConnectionService(backend: LibcurlFTPTransportBackend(
                quarantine: quarantine, caFileForTesting: server.certificateURL, publicationHook: hook))
            let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
            let result = try await service.download(try RemoteURL(location: location, path: "/payload file.txt"),
                                                    session: session, to: destination)
            XCTAssertEqual(result.byteCount, Int64(payload.count))
        }
    }
}

/// A server with one folder that contains one file.
private struct AccentedService: RemoteTransferService {
    let folder: String
    let file: String

    func list(_ path: String) async throws -> [RemoteEntry] {
        [RemoteEntry(name: file, isDirectory: false, size: 6, modified: nil, isRegularFile: true)]
    }
    func stat(_ path: String) async throws -> RemoteEntry? {
        RemotePath.name(path) == folder
            ? RemoteEntry(name: folder, isDirectory: true, size: nil, modified: nil) : try await list(path).first
    }
    nonisolated var quarantine: FileQuarantineSource { .test }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await Download.sftp.run(Data("remote".utf8), to: local, quarantine: quarantine)
    }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { throw Injected() }
    func mkdir(_ path: String) async throws { throw Injected() }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { throw Injected() }
    func remove(_ path: String, directory: Bool) async throws { throw Injected() }
}

/// Its download ends only after a cancellation and then reports a file that it could not remove.
private struct LeftoverBackend: FTPTransportBackend {
    let path: URL

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }
    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        [RemoteEntry(name: "file", isDirectory: false, size: 1, modified: nil)]
    }
    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        throw LocalCopyExecutionFailure(FileManagerError.rollbackFailed(path), disposition: .partialUncertain, affectedPaths: [path])
    }
    func disconnect(_ session: RemoteSession) async {}
}

/// Where the test's own Trash put each item.
private final class TrashPlaces: @unchecked Sendable {
    private let lock = NSLock()
    private var places: [String: URL] = [:]

    func record(_ name: String, _ url: URL) { lock.withLock { places[name] = url } }
    func url(for name: String) -> URL? { lock.withLock { places[name] } }
}
