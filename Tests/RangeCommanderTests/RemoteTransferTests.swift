import AppKit
import CryptoKit
import XCTest
@testable import RangeCommander

@MainActor
final class RemoteTransferTests: XCTestCase {
    private let protocols = ["ftp", "ftps", "sftp"]

    func testEndpointIdentityAndConflictPresentation() throws {
        let ftp = try RemoteLocation(scheme: .ftp, host: "server-a.example", port: 2121)
        let sftp = try RemoteLocation(scheme: .sftp, host: "server-b.example", port: 2222)
        let local = URL(fileURLWithPath: "/local/folder")
        let remote = URL(fileURLWithPath: "/shared/folder")
        let folder = RemoteEntry(name: "folder", isDirectory: true, size: 96, modified: nil)
        let file = RemoteEntry(name: "folder", isDirectory: false, size: 1234, modified: nil, isRegularFile: true)
        let upload = RemoteConflict(source: local, destination: remote, sourceInfo: file, destinationInfo: folder, destinationIsRemote: true)
        let download = RemoteConflict(source: remote, destination: local, sourceInfo: folder, destinationInfo: file)
        let uploadSections = AppModel.remoteConflictComparison(upload, location: ftp)
        let downloadSections = AppModel.remoteConflictComparison(download, location: sftp)
        XCTAssertEqual(uploadSections.map(\.path), ["/local/folder", "ftp://server-a.example:2121/shared/folder"])
        XCTAssertEqual(downloadSections.map(\.path), ["sftp://server-b.example:2222/shared/folder", "/local/folder"])
        for sections in [uploadSections, downloadSections] {
            XCTAssertEqual(sections.map(\.label), [L10n.string("copy.conflict.source"), L10n.string("copy.conflict.destination")])
            let details = sections.map(\.details).joined(separator: "\n")
            XCTAssertTrue(details.contains(L10n.string("copy.conflict.sizeUnknown")))
            XCTAssertTrue(details.contains(ByteCountFormatter.string(fromByteCount: 1234, countStyle: .file)))
            XCTAssertFalse(details.contains(ByteCountFormatter.string(fromByteCount: 96, countStyle: .file)))
        }
        XCTAssertNotEqual(ftp.displayPath("/shared/folder"), sftp.displayPath("/shared/folder"))
        XCTAssertThrowsError(try RemoteLocation(scheme: .ftp, host: "user:password@server"))
    }

    func testConflictComparisonMarksOnlyKnownDifferences() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = AppModel.ConflictItemPresentation(path: "/tmp/a", type: "File", size: 1, date: date)
        let equal = AppModel.ConflictItemPresentation(path: "/tmp/b", type: "File", size: 1, date: date)
        let same = AppModel.conflictComparison(first, equal).map(\.details).joined(separator: "\n")
        XCTAssertFalse(same.contains(L10n.string("copy.conflict.newer")))
        XCTAssertFalse(same.contains(L10n.string("copy.conflict.different")))
        let older = AppModel.ConflictItemPresentation(path: "/tmp/b", type: "File", size: 2, date: date.addingTimeInterval(-60))
        let different = AppModel.conflictComparison(first, older)
        // Only the newer source is marked newer; both sides are marked with a different size.
        XCTAssertTrue(different[0].details.contains(L10n.string("copy.conflict.newer")))
        XCTAssertFalse(different[1].details.contains(L10n.string("copy.conflict.newer")))
        for section in different {
            XCTAssertEqual(section.details.components(separatedBy: L10n.string("copy.conflict.different")).count - 1, 1)
        }
        XCTAssertEqual(AppModel.conflictLocalPath(URL(fileURLWithPath: "/tmp/example")), AppModel.conflictLocalPath(URL(fileURLWithPath: "/private/tmp/example")))
    }

    /// #237: a file conflict must not warn about folder contents, and it names the real Undo command
    /// from the Edit menu. F6 from a server has no Undo, so it points to the Trash instead.
    func testConflictMessageMatchesExistingItemAndUndo() throws {
        let folderWarning = L10n.string("copy.conflict.message.folder")
        let undoCommand = "→ " + L10n.string("action.undo.empty")
        let file = AppModel.conflictMessage(destinationIsDirectory: false, undoAvailable: true)
        XCTAssertTrue(file.contains(L10n.string("copy.conflict.message.file")))
        XCTAssertFalse(file.contains(folderWarning))
        XCTAssertTrue(file.contains(undoCommand))
        let folder = AppModel.conflictMessage(destinationIsDirectory: true, undoAvailable: true)
        XCTAssertTrue(folder.contains(folderWarning))
        XCTAssertFalse(folder.contains(L10n.string("copy.conflict.message.file")))
        XCTAssertTrue(folder.contains(undoCommand))
        for isDirectory in [false, true] {
            let noUndo = AppModel.conflictMessage(destinationIsDirectory: isDirectory, undoAvailable: false)
            XCTAssertFalse(noUndo.contains(undoCommand))
            XCTAssertTrue(noUndo.contains(L10n.string("copy.conflict.message.trash")))
            XCTAssertEqual(noUndo.contains(folderWarning), isDirectory)
        }

        // A server conflict with a local destination uses the same text; only F6 lacks Undo.
        let local = URL(fileURLWithPath: "/local/report.txt"), remote = URL(fileURLWithPath: "/shared/report.txt")
        let remoteFile = RemoteEntry(name: "report.txt", isDirectory: false, size: 1, modified: nil, isRegularFile: true)
        let localFolder = RemoteEntry(name: "report.txt", isDirectory: true, size: nil, modified: nil)
        let download = RemoteConflict(source: remote, destination: local, sourceInfo: remoteFile, destinationInfo: localFolder)
        XCTAssertEqual(AppModel.remoteConflictMessage(download, isMove: false),
                       AppModel.conflictMessage(destinationIsDirectory: true, undoAvailable: true))
        XCTAssertEqual(AppModel.remoteConflictMessage(download, isMove: true),
                       AppModel.conflictMessage(destinationIsDirectory: true, undoAvailable: false))
        let upload = RemoteConflict(source: local, destination: remote, sourceInfo: remoteFile, destinationInfo: remoteFile,
                                    destinationIsRemote: true)
        XCTAssertEqual(AppModel.remoteConflictMessage(upload, isMove: true), L10n.string("remote.conflict.message"))
    }

    /// #237: long paths used to overflow a fixed-height scroll view, which cut off the first heading
    /// and the last details line. Every heading and details line must stay visible and the paths
    /// truncate in the middle, with the full path still available.
    func testConflictAccessoryShowsHeadingsAndDetailsForLongPaths() throws {
        func longPath(_ name: String) -> String {
            "/Users/someone/" + (1...12).map { "nested-folder-\($0)" }.joined(separator: "/") + "/last-folder/" + name
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let source = AppModel.ConflictItemPresentation(path: longPath("source-report.txt"), type: "File", size: 2, date: date)
        let existing = AppModel.ConflictItemPresentation(path: longPath("existing-report.txt"), type: "File", size: 1,
                                                         date: date.addingTimeInterval(-60))
        XCTAssertGreaterThan(source.path.count, 200)
        let sections = AppModel.conflictComparison(source, existing)
        let view = AppModel.conflictAccessoryView(sections)
        view.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
        let all = descendants(view)
        XCTAssertFalse(all.contains { $0 is NSScrollView || $0 is NSTextView }, "No inner scrolling may hide a line")
        let fields = all.compactMap { $0 as? NSTextField }
        for section in sections {
            for text in [section.label, section.details] {
                let field = try XCTUnwrap(fields.first { $0.stringValue == text }, "Missing line \(text)")
                XCTAssertNotEqual(field.lineBreakMode, .byTruncatingMiddle)
                XCTAssertNotEqual(field.lineBreakMode, .byTruncatingTail)
            }
            let path = try XCTUnwrap(fields.first { $0.stringValue == section.path })
            XCTAssertEqual(path.lineBreakMode, .byTruncatingMiddle)
            XCTAssertEqual(path.toolTip, section.path)
            XCTAssertEqual(path.accessibilityValue() as? String, section.path)
            XCTAssertTrue(path.isSelectable)
        }
        // Every line lies inside the accessory view, which stays short and narrow.
        for field in fields {
            // A label's frame extends past its text by its alignment insets; layout uses the text's rectangle.
            let frame = field.superview!.convert(field.alignmentRect(forFrame: field.frame), to: view)
            XCTAssertTrue(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(field.stringValue) is clipped: \(frame)")
            XCTAssertGreaterThanOrEqual(frame.height + 0.5, field.fittingSize.height, "\(field.stringValue) is cut")
        }
        XCTAssertEqual(view.frame.width, 440)
        XCTAssertLessThan(view.frame.height, 200)
        let short = AppModel.conflictAccessoryView(AppModel.conflictComparison(
            AppModel.ConflictItemPresentation(path: "/a/source-report.txt", type: "File", size: 2, date: date),
            AppModel.ConflictItemPresentation(path: "/a/existing-report.txt", type: "File", size: 1, date: date)))
        XCTAssertEqual(view.frame.height, short.frame.height, accuracy: 1, "Height must not depend on path length")
    }

    /// #252: two long paths that differ only in a middle folder used to be drawn identically,
    /// because each path label truncated its own middle and hid exactly that folder.
    func testConflictAccessoryDrawsPathsDifferingInMiddleFolderDifferently() throws {
        let parent = "/private/tmp/RangeCommander-conflict-fixture-with-a-really-long-parent-folder-name/"
        let tail = "/Folder with a rather long and descriptive name/Second level/Third level/data.json"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let sections = AppModel.conflictComparison(
            AppModel.ConflictItemPresentation(path: parent + "left" + tail, type: "File", size: 1, date: date),
            AppModel.ConflictItemPresentation(path: parent + "right" + tail, type: "File", size: 1, date: date))
        XCTAssertEqual(sections[0].details, sections[1].details, "Only the paths may tell the sides apart")
        let view = AppModel.conflictAccessoryView(sections)
        view.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
        let fields = descendants(view).compactMap { $0 as? NSTextField }
        let paths = try sections.map { section in try XCTUnwrap(fields.first { $0.stringValue == section.path }) }
        XCTAssertEqual(paths[0].bounds.size, paths[1].bounds.size)
        func rendering(_ field: NSTextField) throws -> Data {
            let bitmap = try XCTUnwrap(field.bitmapImageRepForCachingDisplay(in: field.bounds))
            field.cacheDisplay(in: field.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.tiffRepresentation)
        }
        XCTAssertNotEqual(try rendering(paths[0]), try rendering(paths[1]), "Source and existing item are drawn identically")

        // The drawn text is measured with the label's real font and width, fits and keeps each side's folder.
        let font = try XCTUnwrap(paths[0].font)
        let drawn = try paths.map { field in
            try XCTUnwrap(field.cell as? ConflictPathCell).displayPath(forWidth: field.bounds.width)
        }
        XCTAssertNotEqual(drawn[0], drawn[1])
        for (text, folder) in zip(drawn, ["/left/", "/right/"]) {
            XCTAssertTrue(text.contains(folder), text)
            XCTAssertTrue(text.hasSuffix("/data.json"), text)
            XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: font]).width, paths[0].bounds.width, text)
        }
        // Selecting, copying, the tooltip and VoiceOver still get the full path.
        for (field, section) in zip(paths, sections) {
            XCTAssertEqual(field.stringValue, section.path)
            XCTAssertEqual(field.toolTip, section.path)
            XCTAssertEqual(field.accessibilityValue() as? String, section.path)
        }
    }

    /// #252: both paths are shortened together, so the first differing unit and the name survive.
    func testConflictDisplayPathsKeepFirstDifferenceVisible() {
        let fits: (String) -> Bool = { $0.count <= 60 }
        let parent = "/private/tmp/RangeCommander-conflict-fixture-with-a-really-long-parent-folder-name/"
        let tail = "/Folder with a rather long and descriptive name/Second level/Third level/data.json"
        // A middle folder differs; plain middle truncation to the same length hides it on both sides.
        let left = parent + "left" + tail, right = parent + "right" + tail
        func middleTruncated(_ path: String) -> String { String(path.prefix(30)) + "…" + String(path.suffix(29)) }
        XCTAssertEqual(middleTruncated(left), middleTruncated(right))
        let middle = AppModel.conflictDisplayPaths(left, right, fits: fits)
        XCTAssertNotEqual(middle.0, middle.1)
        XCTAssertTrue(middle.0.hasPrefix("…/left/") && middle.0.hasSuffix("/data.json"), middle.0)
        XCTAssertTrue(middle.1.hasPrefix("…/right/") && middle.1.hasSuffix("/data.json"), middle.1)
        XCTAssertTrue(fits(middle.0) && fits(middle.1))
        // With more room, the end of the common beginning and the inner folders come back.
        let roomy = AppModel.conflictDisplayPaths(left, right) { $0.count <= 160 }
        XCTAssertEqual(roomy.0, "…/RangeCommander-conflict-fixture-with-a-really-long-parent-folder-name/left" + tail)
        XCTAssertEqual(AppModel.conflictDisplayPaths(right, left) { $0.count <= 160 }.1, roomy.0, "Order-independent")

        // The first unit differs, including a server path against a local one.
        let deep = "/Some folder with a long name/Another folder with a long name/Third level/report.txt"
        let first = AppModel.conflictDisplayPaths("/Volumes/Archive" + deep, "/Users/someone" + deep, fits: fits)
        XCTAssertTrue(first.0.hasPrefix("/Volumes/") && first.0.hasSuffix("/report.txt"), first.0)
        XCTAssertTrue(first.1.hasPrefix("/Users/") && first.1.hasSuffix("/report.txt"), first.1)
        XCTAssertTrue(fits(first.0) && fits(first.1))
        let remote = AppModel.conflictDisplayPaths("ftp://server-a.example:2121/shared" + deep, "/Users/someone" + deep, fits: fits)
        XCTAssertTrue(remote.0.hasPrefix("ftp://server-a.example:2121/") && remote.0.hasSuffix("/report.txt"), remote.0)
        XCTAssertTrue(remote.1.hasPrefix("/Users/") && remote.1.hasSuffix("/report.txt"), remote.1)
        XCTAssertTrue(fits(remote.0) && fits(remote.1))

        // Only the name differs.
        let last = AppModel.conflictDisplayPaths(parent + "source-report.txt", parent + "existing-report.txt", fits: fits)
        XCTAssertTrue(last.0.hasPrefix("…/") && last.0.hasSuffix("/source-report.txt"), last.0)
        XCTAssertTrue(last.1.hasPrefix("…/") && last.1.hasSuffix("/existing-report.txt"), last.1)
        XCTAssertTrue(fits(last.0) && fits(last.1))

        // Paths that fit, and identical ones, stay as they are; the units restore every path.
        let short = ("/a/source-report.txt", "ftp://server-a.example:2121/a/source-report.txt")
        XCTAssertTrue(AppModel.conflictDisplayPaths(short.0, short.1, fits: fits) == short)
        XCTAssertTrue(AppModel.conflictDisplayPaths(left, left, fits: fits) == (left, left))
        for path in [left, short.1, "/", "/a/", "relative/name", "/a//b", "sftp://host:2222/"] {
            XCTAssertEqual(AppModel.conflictPathUnits(path).joined(separator: "/"), path)
        }
        XCTAssertEqual(AppModel.conflictPathUnits(short.1), ["ftp://server-a.example:2121", "a", "source-report.txt"])
    }

    func testRemoteHistoryKeepsEndpointAndActualResultNames() throws {
        let service = MaliciousRemoteService(name: "unused")
        let location = try RemoteLocation(scheme: .sftp, host: "example.test", port: 2222)
        let local = URL(fileURLWithPath: "/local/report.txt")
        let remote = URL(fileURLWithPath: "/shared/report.txt")
        for uploading in [true, false] {
            let request = RemoteCopyRequest(service: service, uploading: uploading,
                paths: [uploading ? local : remote], target: URL(fileURLWithPath: uploading ? "/shared" : "/local"),
                location: location, localIdentities: [], sourceTabID: UUID(), destinationTabID: UUID())
            let actual = URL(fileURLWithPath: uploading ? "/shared/report (2).txt" : "/local/report (2).txt")
            let result = CopyItemResult(source: uploading ? local : remote, destination: actual, outcome: .keptBoth)
            XCTAssertTrue(request.endpointPaths.contains("sftp://example.test:2222/shared"))
            let detail = request.resultDetails([result])
            XCTAssertTrue(detail.contains("report (2).txt"))
            XCTAssertTrue(detail.contains("sftp://example.test:2222/shared/"))
            XCTAssertFalse(detail.contains("password"))
            XCTAssertFalse(detail.contains("@"))
        }
    }

    /// ProFTPD 1.3.9g returns an absolute pathname in MLST and a bare name in MLSD.
    /// Both include type=file, size and whole-second modify, including after MFMT.
    func testProFTPDLookupAndListingAgreeBeforeAndAfterUpload() async throws {
        for kind in ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let server = try XCTUnwrap(f.proftpd)
            let name = "příliš žlutý.txt"
            let remote = f.remote.appendingPathComponent(name)
            let local = f.local.appendingPathComponent(name)
            try Data("hello".utf8).write(to: remote)
            try setModified(remote, 1_600_000_000)
            try Data("replacement".utf8).write(to: local)
            try setModified(local, 981_173_106)

            for uploaded in [false, true] {
                if uploaded {
                    _ = try await copy(f, sources: [local], target: f.remote, upload: true,
                                       conflict: { _ in CopyConflictDecision(choice: .replace) })
                    XCTAssertTrue(server.commands.contains("MFMT"), kind)
                    XCTAssertEqual(try Data(contentsOf: remote), Data("replacement".utf8), kind)
                    XCTAssertEqual(try modified(remote), 981_173_106, kind)
                }
                let before = server.commands.count
                let lookup = try await f.service.stat(remote.path)
                let entries = try await f.service.list(f.root)
                let listed = try XCTUnwrap(entries.first { $0.name == name }, kind)
                let expected = RemoteEntry(name: name, isDirectory: false, size: uploaded ? 11 : 5,
                                           modified: Date(timeIntervalSince1970: uploaded ? 981_173_106 : 1_600_000_000),
                                           isRegularFile: true)
                XCTAssertEqual(lookup, expected, kind)
                XCTAssertEqual(listed, expected, kind)
                // ExtendedLog is written just after the server sends the reply.
                let deadline = ContinuousClock.now + .seconds(1)
                while !server.commands.dropFirst(before).contains("MLSD") && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(server.commands.dropFirst(before).filter { ["MLST", "MLSD"].contains($0) }, ["MLST", "MLSD"], kind)
                XCTAssertEqual(server.commands.contains("AUTH"), kind == "proftpd-ftps", kind)
                XCTAssertEqual(server.commands.contains("PROT"), kind == "proftpd-ftps", kind)
            }
        }
    }

    func testProFTPDRenameAndDeleteFileAndTreeInsideOnly() async throws {
        for kind in ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let outside = f.local.appendingPathComponent("outside")
            do {
                _ = try await f.service.list(f.local.path)
                XCTFail("\(kind): listed the sibling folder")
            } catch {}
            do {
                try await f.service.mkdir(outside.path)
                XCTFail("\(kind): created a folder outside the fixture root")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path), kind)

            let folder = f.remote.appendingPathComponent("new folder")
            let renamed = f.remote.appendingPathComponent("přejmenovaná složka")
            try await f.service.mkdir(folder.path)
            try await f.service.mkdir(folder.path + "/sub")
            try Data("nested".utf8).write(to: folder.appendingPathComponent("sub/file.txt"))
            try await f.service.rename(folder.path, to: renamed.path, replace: false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), kind)
            XCTAssertEqual(try Data(contentsOf: renamed.appendingPathComponent("sub/file.txt")), Data("nested".utf8), kind)
            let file = f.remote.appendingPathComponent("single.txt")
            try Data("single".utf8).write(to: file)
            let engine = RemoteTransferEngine(service: f.service)
            let plan = try await engine.remoteTree([file.path, renamed.path], forDeletion: true)
            XCTAssertEqual(plan.count, 4, kind)
            try await engine.delete(plan)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root), [], kind)
        }
    }

    /// #257: F8 on "a " beside "a" deletes only "a ", never the name without the space.
    func testDeletingANameWithATrailingSpaceLeavesTheSiblingWithoutItUntouched() async throws {
        for kind in protocols + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let plain = f.remote.appendingPathComponent("a")
            let spaced = f.remote.appendingPathComponent("a ")
            try Data("plain".utf8).write(to: plain)
            try Data("spaced".utf8).write(to: spaced)
            let engine = RemoteTransferEngine(service: f.service)
            let path = (f.root == "/" ? "" : f.root) + "/a "
            do {
                let plan = try await engine.remoteTree([path], forDeletion: true)
                try await engine.delete(plan)
            } catch {
                XCTFail("\(kind): \(error)")
            }
            if let recorder = f.commandRecorder {
                XCTAssertTrue(recorder.pathCommands.contains("DELE " + path), kind)
            }
            XCTAssertEqual(try? Data(contentsOf: plain), Data("plain".utf8), "\(kind): the unselected file changed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: spaced.path), "\(kind): the selected file remains")
        }
    }

    func testRemotePathConfirmationPreservesUneditedBytes() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            _ = try folder("a", in: f.remote)
            _ = try folder("a ", in: f.remote)
            let panel = PanelModel(directory: f.local)
            try attach(f, to: panel)
            defer { panel.detachRemote() }
            try await awaitObservation(description: "Connected") { !panel.isLoading }
            let spaced = RemotePath.child(f.root, "a ")
            panel.navigate(toPath: spaced)
            try await awaitObservation(description: "Opened spaced folder") { !panel.isLoading }
            XCTAssertEqual(Array(panel.currentNavigationAddress.path.utf8), Array(spaced.utf8), kind)
            panel.pathText = panel.currentNavigationAddress.path
            panel.navigateFromPath()
            try await awaitObservation(description: "Confirmed path") { !panel.isLoading }
            XCTAssertNil(panel.loadError)
            XCTAssertEqual(Array(panel.directory.path.utf8), Array(spaced.utf8), kind)
            panel.pathText = "  " + spaced + "  "
            panel.navigateFromPath()
            try await awaitObservation(description: "Typed path") { !panel.isLoading }
            XCTAssertEqual(panel.directory.path, RemotePath.child(f.root, "a"), kind)
        }
    }

    func testRemotePathComponentsSplitAtSlashScalars() {
        XCTAssertEqual(RemotePath.components("/"), [])
        XCTAssertEqual(RemotePath.components("//root/../\u{301}x//"), ["root", "..", "\u{301}x"])
    }

    func testRemotePathScalarBoundaries() async throws {
        let leaf = "\u{301}x"
        let ftp = try RemoteLocation(scheme: .ftp, host: "127.0.0.1", path: "/root")
        let f = try await fixture("sftp"); defer { f.stop() }
        let ftpFixture = try await fixture("ftp"); defer { ftpFixture.stop() }
        for dot in [".", ".."] {
            let suffix = "/" + dot + "/" + leaf
            XCTAssertThrowsError(try RemoteURL(location: ftp, path: "/root" + suffix)) {
                XCTAssertEqual($0 as? RemoteURLError, .invalidPath)
            }
            // The FTP service refuses the path before any command reaches the server.
            do {
                _ = try await ftpFixture.service.stat("/docs" + suffix)
                XCTFail("FTP accepted \(suffix)")
            } catch {
                XCTAssertEqual(error as? RemoteURLError, .invalidPath)
            }
            do {
                _ = try await f.service.stat(f.root + suffix)
                XCTFail("Accepted \(suffix)")
            } catch {
                XCTAssertEqual(error as? SFTPConnectionError, .invalidRemotePath)
            }
            let target = try AppModel.transferDestinationURL("/root" + suffix, isRemote: true)
            XCTAssertEqual(target.path, (dot == "." ? "/root/" : "/") + leaf)
            XCTAssertEqual(RemotePath.contains(target.path, root: "/root"), dot == ".")
        }
        XCTAssertThrowsError(try RemotePath.validateName("../" + leaf))
        XCTAssertNoThrow(try RemotePath.validateName(leaf))
        XCTAssertEqual(try RemotePath.absolute("/" + leaf), "/" + leaf)
        XCTAssertEqual(try AppModel.transferDestinationURL("/" + leaf, isRemote: true).path, "/" + leaf)
    }

    func testRemotePathSingleNameValidation() async throws {
        let leaf = "\u{301}x"
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let parent = try folder("parent", in: f.remote)
            let path = RemotePath.child(f.root, "parent")
            func create(_ name: String) async throws {
                if let service = f.sftpService {
                    try await service.createDirectory(at: path, named: name)
                } else {
                    let ftp = try XCTUnwrap(f.service as? FTPTransferService)
                    let url = try RemoteURL(location: ftp.session.location, path: path)
                    try await ftp.service.createDirectory(at: url, named: name, session: ftp.session)
                }
            }
            do {
                try await create("../" + leaf)
                XCTFail("Accepted a slash in a single name on \(kind)")
            } catch {
                if kind == "ftp" {
                    XCTAssertEqual(error as? FTPConnectionError, .invalidLocation)
                } else {
                    XCTAssertEqual(error as? SFTPConnectionError, .invalidRemoteName)
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.remote.appendingPathComponent(leaf).path))
            try await create(leaf)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [leaf])
            let entry = try await f.service.stat(RemotePath.child(path, leaf))
            XCTAssertEqual(entry?.name, leaf)
        }
    }

    func testFTPExactNamesAcrossCommandsAndTransfers() async throws {
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let recorder = try XCTUnwrap(f.commandRecorder)
            let folderPath = RemotePath.child(f.root, "docs ")
            let plain = try folder("docs", in: f.remote)
            let sibling = plain.appendingPathComponent("file")
            let untouched = Data("untouched".utf8)
            try untouched.write(to: sibling)
            try await f.service.mkdir(folderPath)
            let spaced = f.remote.appendingPathComponent("docs ")
            let other = spaced.appendingPathComponent("file")
            try untouched.write(to: other)
            let source = f.local.appendingPathComponent("source")
            let bytes = Data("selected".utf8)
            try bytes.write(to: source)
            let path = RemotePath.child(folderPath, " file ")
            try await f.service.write(source, to: path)
            XCTAssertEqual(try Data(contentsOf: spaced.appendingPathComponent(" file ")), bytes)
            let destination = try folder("download", in: f.local)
            _ = try await copy(f, sources: [URL(fileURLWithPath: path)], target: destination, upload: false)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(" file ")), bytes)
            let renamed = RemotePath.child(folderPath, " ")
            try await f.service.rename(path, to: renamed, replace: false)
            XCTAssertEqual(try Data(contentsOf: spaced.appendingPathComponent(" ")), bytes)
            _ = try await copy(f, sources: [URL(fileURLWithPath: renamed)], target: destination, upload: false, move: true)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(" ")), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: spaced.appendingPathComponent(" ").path))
            XCTAssertEqual(try Data(contentsOf: sibling), untouched)
            XCTAssertEqual(try Data(contentsOf: other), untouched)
            let trailing = RemotePath.child(folderPath, "file ")
            try await f.service.write(source, to: trailing)
            _ = try await copy(f, sources: [URL(fileURLWithPath: trailing)], target: destination, upload: false, move: true)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file ")), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: spaced.appendingPathComponent("file ").path))
            XCTAssertEqual(try Data(contentsOf: other), untouched)
            // The first component follows the encoded root slash in a libcurl URL.
            let atRoot = RemotePath.child(f.root, " ")
            try await f.service.write(source, to: atRoot)
            let downloaded = f.local.appendingPathComponent("root-download")
            try await f.service.read(atRoot, to: downloaded, quarantine: .test)
            XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(" ")), bytes)
            let commands = recorder.pathCommands
            for command in ["MKD " + folderPath, "RNFR " + path, "RNTO " + renamed, "DELE " + renamed,
                            "DELE " + trailing, "STOR file ", "RETR file ", "MLST " + path, "RETR " + path,
                            "STOR " + path, "RETR " + renamed, "STOR " + atRoot, "RETR " + atRoot] {
                XCTAssertTrue(commands.contains(command), "\(kind) \(command.debugDescription) \(commands)")
            }
            XCTAssertTrue(commands.contains("CWD docs ") || commands.contains("CWD " + folderPath), kind)
            let panel = PanelModel(directory: f.local)
            try attach(f, to: panel)
            defer { panel.detachRemote() }
            try await awaitObservation(description: "Connected") { !panel.isLoading }
            panel.pathText = "  " + RemotePath.child(f.root, "docs") + "  "
            panel.navigateFromPath()
            try await awaitObservation(description: "Typed path") { !panel.isLoading }
            XCTAssertEqual(panel.directory.path, RemotePath.child(f.root, "docs"))
        }
    }

    /// #257: engine uploads, folder deletion and a leading space in a middle folder keep exact names;
    /// a local name with a control character is refused before anything changes on the server.
    func testFTPEngineKeepsExactNamesForFoldersAndUploads() async throws {
        let mutations = ["STOR", "RNFR", "RNTO", "DELE", "MKD", "RMD", "MFMT"]
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let recorder = try XCTUnwrap(f.commandRecorder)
            let untouched = Data("untouched".utf8)
            let bytes = Data("selected".utf8)
            let plain = try folder("docs", in: f.remote)
            try untouched.write(to: plain.appendingPathComponent("x "))
            let spaced = try folder("docs ", in: f.remote)
            let spacedPath = RemotePath.child(f.root, "docs ")
            let source = f.local.appendingPathComponent("x ")
            try bytes.write(to: source)
            _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: spacedPath), upload: true)
            XCTAssertEqual(try Data(contentsOf: spaced.appendingPathComponent("x ")), bytes, kind)
            XCTAssertEqual(try Data(contentsOf: plain.appendingPathComponent("x ")), untouched, kind)
            XCTAssertTrue(recorder.pathCommands.contains("RNTO " + RemotePath.child(spacedPath, "x ")), "\(kind) \(recorder.pathCommands)")

            let lead = try folder(" lead", in: f.remote)
            try bytes.write(to: lead.appendingPathComponent(" f"))
            try untouched.write(to: lead.appendingPathComponent("f"))
            let destination = try folder("download", in: f.local)
            let leadFile = RemotePath.child(RemotePath.child(f.root, " lead"), " f")
            _ = try await copy(f, sources: [URL(fileURLWithPath: leadFile)], target: destination, upload: false)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(" f")), bytes, kind)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("f").path), kind)
            XCTAssertTrue(recorder.pathCommands.contains("RETR " + leadFile) || recorder.pathCommands.contains("RETR  f"),
                          "\(kind) \(recorder.pathCommands)")

            let engine = RemoteTransferEngine(service: f.service)
            try await engine.delete(try await engine.remoteTree([spacedPath], forDeletion: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: spaced.path), kind)
            XCTAssertEqual(try Data(contentsOf: plain.appendingPathComponent("x ")), untouched, kind)
            XCTAssertTrue(recorder.pathCommands.contains("RMD " + spacedPath), "\(kind) \(recorder.pathCommands)")

            let unsafe = f.local.appendingPathComponent("bad\nname")
            try bytes.write(to: unsafe)
            let before = recorder.pathCommands.count
            let serverBefore = try FileManager.default.contentsOfDirectory(atPath: f.remote.path).sorted()
            do {
                _ = try await copy(f, sources: [unsafe], target: URL(fileURLWithPath: f.root), upload: true)
                XCTFail("\(kind): uploaded a name with a control character")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("bad\nname".debugDescription), "\(kind) \(error)")
            }
            let added = recorder.pathCommands.dropFirst(before)
            XCTAssertFalse(added.contains { mutations.contains(String($0.prefix { $0 != " " })) }, "\(kind) \(Array(added))")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.remote.path).sorted(), serverBefore, kind)
        }
    }

    func testFTPRejectsUnsafeNamesBeforeMutation() async throws {
        for kind in ["ftp", "ftps"] + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let recorder = try XCTUnwrap(f.commandRecorder)
            let before = recorder.pathCommands
            for name in ["bad\nname", "bad\rname", "bad\0name"] {
                do {
                    try await f.service.rename(RemotePath.child(f.root, "source"), to: RemotePath.child(f.root, name), replace: false)
                    XCTFail(kind)
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains(name.debugDescription), "\(kind) \(error)")
                }
            }
            XCTAssertEqual(recorder.pathCommands, before)
        }
    }

    func testTreesAndMultipleRootsRoundTripWithHashesAndEmptyDirectories() async throws {
        for kind in protocols + ProFTPDTestServer.kinds {
            let f = try await fixture(kind); defer { f.stop() }
            let source = try makeTree(in: f.local)
            let extra = f.local.appendingPathComponent("další.txt")
            try Data("another root".utf8).write(to: extra)
            let samples = RemoteSamples()
            let results = try await copy(f, sources: [source, extra], target: URL(fileURLWithPath: f.root), upload: true, progress: samples.record)
            XCTAssertEqual(results.count, 2, kind)
            XCTAssertEqual(try tree(source), try tree(f.remote.appendingPathComponent(source.lastPathComponent)), kind)
            XCTAssertEqual(samples.last?.completedBytes, samples.last?.totalBytes)
            XCTAssertTrue(samples.hasIntermediateBytes, kind)
            let destination = try folder("download", in: f.local)
            let downloaded = try await copy(f, sources: [URL(fileURLWithPath: f.root + "/" + source.lastPathComponent), URL(fileURLWithPath: f.root + "/" + extra.lastPathComponent)], target: destination, upload: false)
            XCTAssertEqual(downloaded.count, 2)
            XCTAssertEqual(try tree(source), try tree(destination.appendingPathComponent(source.lastPathComponent)), kind)
            XCTAssertEqual(try Data(contentsOf: extra), try Data(contentsOf: destination.appendingPathComponent(extra.lastPathComponent)))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".RangeCommander") })
        }
    }

    func testAllConflictChoicesBothDirectionsPreserveOrReplaceBytesAndReportResults() async throws {
        for kind in protocols {
            let f = try await fixture(kind); defer { f.stop() }
            for uploading in [true, false] {
                for (index, choice) in [CopyConflictChoice.skip, .keepBoth, .replace].enumerated() {
                    let name = "conflict-\(uploading)-\(index).txt"
                    let local = f.local.appendingPathComponent(name), remote = f.remote.appendingPathComponent(name)
                    let new = Data("new source bytes".utf8), old = Data("old".utf8)
                    try (uploading ? new : old).write(to: local)
                    try (uploading ? old : new).write(to: remote)
                    let result = try await copy(f, sources: [uploading ? local : URL(fileURLWithPath: f.root + "/" + name)], target: uploading ? URL(fileURLWithPath: f.root) : f.local, upload: uploading, conflict: { info in
                        XCTAssertEqual(info.sourceInfo.size, Int64(new.count))
                        XCTAssertEqual(info.destinationInfo.size, Int64(old.count))
                        XCTAssertEqual(info.destinationIsRemote, uploading)
                        return CopyConflictDecision(choice: choice)
                    })
                    let destination = uploading ? remote : local
                    switch choice {
                    case .skip:
                        XCTAssertEqual(result.first?.outcome, .skipped)
                        XCTAssertEqual(try Data(contentsOf: destination), old)
                    case .keepBoth:
                        XCTAssertEqual(result.first?.outcome, .keptBoth)
                        XCTAssertEqual(try Data(contentsOf: destination), old)
                        XCTAssertEqual(try Data(contentsOf: destination.deletingLastPathComponent().appendingPathComponent(result[0].destination.lastPathComponent)), new)
                    case .replace:
                        XCTAssertEqual(result.first?.outcome, .replaced)
                        XCTAssertEqual(try Data(contentsOf: destination), new)
                    case .cancel: XCTFail()
                    }
                }
            }
        }
    }

    func testCancellationMidLargeFileAndMidTreeLeavesNoPublishedPartialRoot() async throws {
        for kind in protocols {
            for uploading in [true, false] {
                for isTree in [false, true] {
                    let f = try await fixture(kind, slow: true); defer { f.stop() }
                    let sourceDirectory = uploading ? f.local : f.remote
                    let root = isTree ? try folder("cancel-tree", in: sourceDirectory) : sourceDirectory
                    if isTree { _ = try folder("empty", in: root); try Data("small".utf8).write(to: root.appendingPathComponent("a.txt")) }
                    let large = root.appendingPathComponent("z-large.bin")
                    let payload = Data(repeating: 0x5a, count: 8 * 1024 * 1024)
                    try payload.write(to: large)
                    let selected = isTree ? root : large
                    let target = uploading ? URL(fileURLWithPath: f.root) : f.local
                    let source = uploading ? selected : URL(fileURLWithPath: f.root + "/" + selected.lastPathComponent)
                    let relay = RemoteCancellationRelay()
                    let task = Task { try await self.copy(f, sources: [source], target: target, upload: uploading, progress: { value in
                        if let bytes = value.completedBytes, bytes > 128 * 1024, bytes < (value.totalBytes ?? 0) { relay.cancel() }
                    }) }
                    relay.install { task.cancel() }
                    do { _ = try await task.value; XCTFail("Must cancel \(kind) \(uploading) \(isTree)") } catch {
                        if uploading {
                            XCTAssertTrue(error.localizedDescription.contains(L10n.string("transfers.cancelled")))
                            XCTAssertFalse(error.localizedDescription.contains("CancellationError"))
                            XCTAssertTrue(error.localizedDescription.contains(".RangeCommander-upload-"))
                        }
                    }
                    XCTAssertTrue(task.isCancelled)
                    XCTAssertEqual(try Data(contentsOf: large), payload)
                    let destinationRoot = (uploading ? f.remote : f.local).appendingPathComponent(selected.lastPathComponent)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destinationRoot.path), "No partial final root: \(kind)")
                    let names = try FileManager.default.contentsOfDirectory(atPath: (uploading ? f.remote : f.local).path)
                    if uploading { XCTAssertTrue(names.contains { $0.hasPrefix(".RangeCommander-upload-") }) }
                    else { XCTAssertFalse(names.contains { $0.hasPrefix(".RangeCommander") }) }
                    // curl discards only this request's handle, retaining session credentials
                    // for the next request; SFTP closes the remote file and keeps its session (#217).
                    let next = sourceDirectory.appendingPathComponent("after-cancel.txt")
                    try Data("next transfer".utf8).write(to: next)
                    let nextSource = uploading ? next : URL(fileURLWithPath: RemotePath.child(f.root, next.lastPathComponent))
                    _ = try await copy(f, sources: [nextSource], target: target, upload: uploading)
                    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: next)),
                                   SHA256.hash(data: try Data(contentsOf: (uploading ? f.remote : f.local).appendingPathComponent(next.lastPathComponent))))
                    if let service = f.sftpService {
                        let connected = await service.isConnected
                        XCTAssertTrue(connected, "\(uploading) \(isTree)")
                        XCTAssertEqual(f.sftp?.loginCount, 1, "No new login: \(uploading) \(isTree)")
                    }
                }
            }
        }
    }

    /// #197: a folder upload and download reuse one control connection, and the number of
    /// listings grows with the number of folders, not files.
    func testFTPFolderTransfersReuseTheControlConnectionAndListPerFolder() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp)
            // A panel lists its folder when it connects; that also tells the session that the
            // server answers MLSD, which the first upload would otherwise ask once.
            _ = try await f.service.list(f.root)
            var listings: [String: [Int]] = [:]
            for count in [20, 200] {
                let source = try folder("batch-\(count)", in: f.local)
                let sub = try folder("sub", in: source)
                for index in 0..<count { try Data("file \(index)".utf8).write(to: source.appendingPathComponent("f\(index).txt")) }
                for index in 0..<2 { try Data("sub \(index)".utf8).write(to: sub.appendingPathComponent("s\(index).txt")) }

                var before = server.commands
                _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true)
                var commands = Array(server.commands.dropFirst(before.count))
                let uploadConnections = commands.filter { $0 == "CONNECT" }.count
                let uploadListings = commands.filter { $0 == "MLSD" || $0 == "LIST" }.count
                let uploadLookups = commands.filter { $0 == "MLST" }.count
                XCTAssertEqual(try tree(source), try tree(f.remote.appendingPathComponent(source.lastPathComponent)), "\(kind) \(count)")

                let destination = try folder("download-\(count)", in: f.local)
                before = server.commands
                _ = try await copy(f, sources: [URL(fileURLWithPath: RemotePath.child(f.root, source.lastPathComponent))], target: destination, upload: false)
                commands = Array(server.commands.dropFirst(before.count))
                let downloadConnections = commands.filter { $0 == "CONNECT" }.count
                let downloadListings = commands.filter { $0 == "MLSD" || $0 == "LIST" }.count
                let downloadLookups = commands.filter { $0 == "MLST" }.count
                XCTAssertEqual(try tree(source), try tree(destination.appendingPathComponent(source.lastPathComponent)), "\(kind) \(count)")

                let engine = RemoteTransferEngine(service: f.service)
                before = server.commands
                let plan = try await engine.remoteTree([RemotePath.child(f.root, source.lastPathComponent)], forDeletion: true)
                try await engine.delete(plan)
                commands = Array(server.commands.dropFirst(before.count))
                let deleteConnections = commands.filter { $0 == "CONNECT" }.count
                let deleteListings = commands.filter { $0 == "MLSD" || $0 == "LIST" }.count
                let deleteLookups = commands.filter { $0 == "MLST" }.count
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.remote.appendingPathComponent(source.lastPathComponent).path))

                print("ISSUE197 \(kind) files=\(count) upload connections=\(uploadConnections) listings=\(uploadListings) MLST=\(uploadLookups); download connections=\(downloadConnections) listings=\(downloadListings) MLST=\(downloadLookups); delete connections=\(deleteConnections) listings=\(deleteListings) MLST=\(deleteLookups)")
                XCTAssertLessThanOrEqual(uploadConnections, 2, "\(kind) upload of \(count) files")
                XCTAssertLessThanOrEqual(downloadConnections, 2, "\(kind) download of \(count) files")
                XCTAssertLessThanOrEqual(deleteConnections, 2, "\(kind) deletion of \(count) files")
                listings["upload", default: []].append(uploadListings)
                listings["download", default: []].append(downloadListings)
                listings["delete", default: []].append(deleteListings)
            }
            for (operation, counts) in listings {
                XCTAssertEqual(Set(counts).count, 1, "\(kind) \(operation): listings must not grow with files: \(counts)")
            }
            // The panel's listing and all six transfers and deletions shared one login.
            XCTAssertEqual(server.controlConnectionCount, 1, "\(kind): the session must keep one control connection")
        }
    }

    /// #197: a session keeps its control connection between requests. A server that closes it,
    /// between requests or during a transfer, costs at most the request that was using it.
    func testFTPServerClosingTheControlConnectionFailsAtMostTheRequestUsingIt() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind, slow: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp)
            _ = try await f.service.list(f.root)
            var connections = server.controlConnectionCount
            try server.dropControlConnections()
            do { _ = try await f.service.list(f.root) } catch {
                // Only the request that found the closed connection may fail.
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
            _ = try await f.service.list(f.root)
            XCTAssertEqual(server.controlConnectionCount, connections + 1, "\(kind): \(server.commands)")

            for uploading in [false, true] {
                let source = (uploading ? f.local : f.remote).appendingPathComponent("dropped-\(uploading).bin")
                try Data(repeating: 0x33, count: 8 * 1024 * 1024).write(to: source)
                let relay = RemoteCancellationRelay()
                relay.install { DispatchQueue.global().async { try? server.dropControlConnections() } }
                let destinationDirectory = uploading ? f.remote : f.local
                do {
                    _ = try await copy(f, sources: [uploading ? source : URL(fileURLWithPath: RemotePath.child(f.root, source.lastPathComponent))],
                                       target: uploading ? URL(fileURLWithPath: f.root) : f.local, upload: uploading, progress: { value in
                        if let bytes = value.completedBytes, bytes > 128 * 1024, bytes < (value.totalBytes ?? 0) { relay.cancel() }
                    })
                    XCTFail("A closed connection must fail the transfer: \(kind) \(uploading)")
                } catch {
                    XCTAssertFalse(error.localizedDescription.isEmpty)
                }
                if !uploading { XCTAssertFalse(FileManager.default.fileExists(atPath: destinationDirectory.appendingPathComponent(source.lastPathComponent).path)) }
                let names = try FileManager.default.contentsOfDirectory(atPath: destinationDirectory.path)
                // The upload keeps its hidden staging item, as before #197; the download removes its own.
                if uploading { XCTAssertTrue(names.contains { $0.hasPrefix(".RangeCommander-upload-") }, "\(kind): \(names)") }
                else { XCTAssertFalse(names.contains { $0.hasPrefix(".RangeCommander") }, "\(kind): \(names)") }
                XCTAssertEqual(try Data(contentsOf: source).count, 8 * 1024 * 1024)

                connections = server.controlConnectionCount
                let entries = try await f.service.list(f.root)
                XCTAssertTrue(entries.contains { $0.name == "payload file.txt" })
                XCTAssertEqual(server.controlConnectionCount, connections + 1, "\(kind) \(uploading): \(server.commands)")
            }
        }
    }

    /// #197: listings are reused within an upload, but the target folder is listed again before
    /// the staged upload is renamed, so a name that appeared during a long upload is kept.
    func testFTPUploadLooksUpTheTargetNameAgainBeforeRenaming() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind, slow: true); defer { f.stop() }
            let source = f.local.appendingPathComponent("late.bin")
            try Data(repeating: 0x44, count: 4 * 1024 * 1024).write(to: source)
            let competitor = f.remote.appendingPathComponent(source.lastPathComponent)
            let relay = RemoteCancellationRelay()
            relay.install { try? Data("other".utf8).write(to: competitor) }
            do {
                _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, progress: { value in
                    if let bytes = value.completedBytes, bytes > 128 * 1024 { relay.cancel() }
                })
                XCTFail("A name that appeared during the upload must not be replaced: \(kind)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(".RangeCommander-upload-"), "\(kind): \(error.localizedDescription)")
            }
            XCTAssertEqual(try Data(contentsOf: competitor), Data("other".utf8), kind)
        }
    }

    /// #44, #197: every item of an FTP deletion or download checks its folders on the server
    /// again. A folder replaced by a link to another folder after the first item stops the
    /// operation before it touches anything there.
    func testFTPFolderReplacedByALinkDuringDeletionOrDownloadStopsTheOperation() async throws {
        for kind in ["ftp", "ftps"] {
            for deleting in [true, false] {
                let f = try await fixture(kind); defer { f.stop() }
                let folder = f.remote.appendingPathComponent("R/D"), victim = f.remote.appendingPathComponent("victim")
                for directory in [folder, victim] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    // Equal sizes, different contents: a size check alone cannot notice the swap.
                    let mark = directory == victim ? "V" : "D"
                    for name in ["a", "b", "c"] { try Data("\(mark) \(name)".utf8).write(to: directory.appendingPathComponent("\(name).txt")) }
                }
                let victimBefore = try tree(victim)
                let after = RemoteCancellationRelay()
                after.install {
                    try? FileManager.default.moveItem(at: folder, to: f.remote.appendingPathComponent("R/moved"))
                    try? FileManager.default.createSymbolicLink(at: folder, withDestinationURL: victim)
                }
                let service = InterruptedRemoteService(inner: f.service, after: after)
                let label = "\(kind) \(deleting ? "delete" : "download")"
                if deleting {
                    let engine = RemoteTransferEngine(service: service)
                    let plan = try await engine.remoteTree(["/R"], forDeletion: true)
                    do {
                        try await engine.delete(plan)
                        XCTFail("A folder replaced by a link must stop the deletion: \(label)")
                    } catch {
                        XCTAssertFalse(error.localizedDescription.isEmpty)
                    }
                } else {
                    let destination = try self.folder("download", in: f.local)
                    do {
                        _ = try await copy(f, sources: [URL(fileURLWithPath: "/R")], target: destination, upload: false, through: service)
                        XCTFail("A folder replaced by a link must stop the download: \(label)")
                    } catch {
                        XCTAssertFalse(error.localizedDescription.isEmpty)
                    }
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], label)
                }
                XCTAssertTrue(after.wasRequested, "The folder was replaced: \(label)")
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.path), victim.path, label)
                XCTAssertEqual(try tree(victim), victimBefore, label)
            }
        }
    }

    /// #197: a server with MLSD but without MLST: every lookup lists the parent folder
    /// instead, and an upload, download and deletion of a tree still work.
    func testFTPServerWithoutMLSTTransfersAndDeletesThroughFolderListings() async throws {
        for kind in ["ftp", "ftps"] {
            let f = try await fixture(kind, noMLST: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp)
            let source = try makeTree(in: f.local)
            _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true)
            let uploaded = f.remote.appendingPathComponent(source.lastPathComponent)
            XCTAssertEqual(try tree(source), try tree(uploaded), kind)

            let destination = try folder("download", in: f.local)
            _ = try await copy(f, sources: [URL(fileURLWithPath: RemotePath.child(f.root, source.lastPathComponent))], target: destination, upload: false)
            XCTAssertEqual(try tree(source), try tree(destination.appendingPathComponent(source.lastPathComponent)), kind)

            let engine = RemoteTransferEngine(service: f.service)
            try await engine.delete(try await engine.remoteTree([RemotePath.child(f.root, source.lastPathComponent)], forDeletion: true))
            XCTAssertFalse(FileManager.default.fileExists(atPath: uploaded.path), kind)
            // The session asked once and then listed folders.
            XCTAssertEqual(server.commands.filter { $0 == "MLST" }.count, 1, "\(kind): \(server.commands)")
            XCTAssertFalse(server.commands.contains("LIST"), kind)
        }
    }

    func testServerMkdirRenameAndConfirmedRecursiveDeleteNeverFollowSymlinks() async throws {
        for kind in protocols {
            let f = try await fixture(kind); defer { f.stop() }
            let path = f.root + "/ops"
            try await f.service.mkdir(path)
            try await f.service.mkdir(path + "/empty")
            try Data("file".utf8).write(to: f.remote.appendingPathComponent("ops/file.txt"))
            let sentinel = f.local.appendingPathComponent("protected.txt")
            try Data("protected".utf8).write(to: sentinel)
            try FileManager.default.createSymbolicLink(atPath: f.remote.appendingPathComponent("ops/link").path, withDestinationPath: f.local.path)
            try await f.service.rename(path, to: f.root + "/renamed", replace: false)
            let engine = RemoteTransferEngine(service: f.service)
            let plan = try await engine.remoteTree([f.root + "/renamed"], forDeletion: true)
            XCTAssertEqual(plan.count, 4, kind)
            XCTAssertFalse(plan.contains { $0.path.contains("protected") })
            do {
                _ = try await engine.remoteTree([f.root + "/renamed"])
                XCTFail("Download must reject a symlink")
            } catch {}
            try await engine.delete(plan)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.remote.appendingPathComponent("renamed").path))
            XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "protected")
        }
    }

    /// #190: Return on a link to a folder lists the target, through MLSD, LIST and SFTP.
    func testEnterOnALinkToAFolderListsItsTargetAndALinkToAFileIsNotAFolder() async throws {
        for (kind, noMLSD) in [("ftp", false), ("ftp", true), ("sftp", false)] {
            let label = noMLSD ? "ftp LIST" : kind
            let f = try await fixture(kind, noMLSD: noMLSD); defer { f.stop() }
            let fileManager = FileManager.default
            let site = try folder("site", in: f.remote)
            try Data("page".utf8).write(to: site.appendingPathComponent("index.html"))
            try Data("text".utf8).write(to: f.remote.appendingPathComponent("note.txt"))
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("www").path, withDestinationPath: "site")
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("alias.txt").path, withDestinationPath: "note.txt")
            let defaults = try isolatedTestDefaults().defaults
            let model = AppModel(userDefaults: defaults)
            let panel = model.leftPanel
            try await awaitState(of: panel, description: "local load") { !panel.isLoading }
            try attach(f, to: panel)
            try await awaitState(of: panel, description: "\(label) listing") { !panel.isLoading }
            model.activate(.left)
            let root = panel.directory

            let link = try XCTUnwrap(panel.entries.first { $0.name == "www" }, label)
            XCTAssertEqual(link.displayKind, L10n.string("file.link"), label)
            XCTAssertFalse(link.isDirectory, label)
            XCTAssertEqual(link.selectionSize, .unavailable, label)
            XCTAssertEqual(panel.entries.first { $0.name == "alias.txt" }?.displayKind, L10n.string("file.link"), label)
            model.open(link)
            try await awaitState(of: panel, description: "\(label) link listing") { !panel.isLoading }
            XCTAssertNil(model.errorMessage, label)
            XCTAssertNil(panel.loadError, label)
            XCTAssertEqual(panel.directory.path, RemotePath.child(f.root, "www"), label)
            XCTAssertEqual(panel.entries.map(\.name), ["index.html"], label)

            // A link to a file cannot be entered: a clear message, and the panel stays put.
            panel.goParent()
            try await awaitState(of: panel, description: "\(label) parent listing") { !panel.isLoading }
            XCTAssertEqual(panel.directory, root, label)
            let fileLink = try XCTUnwrap(panel.entries.first { $0.name == "alias.txt" }, label)
            model.open(fileLink)
            try await awaitState(of: panel, description: "\(label) file link") { !panel.isLoading }
            XCTAssertNil(model.errorMessage, label)
            XCTAssertEqual(panel.directory, root, label)
            XCTAssertTrue(panel.loadError?.contains(L10n.string("remote.link.notFolder", "alias.txt")) == true,
                          "\(label): \(panel.loadError ?? "nil")")
        }
    }

    /// #190: an explicitly selected link to a file downloads the target's bytes as a file. A link
    /// to a folder or a broken link is refused; deleting a link removes only the link (#44).
    func testSelectedLinkDownloadsItsTargetFileAndDeletionRemovesOnlyTheLink() async throws {
        for (kind, noMLSD) in [("ftp", false), ("ftp", true), ("sftp", false)] {
            let label = noMLSD ? "ftp LIST" : kind
            let f = try await fixture(kind, noMLSD: noMLSD); defer { f.stop() }
            let fileManager = FileManager.default
            let payload = Data((0..<(96 * 1024)).map { UInt8($0 % 239) })
            try payload.write(to: f.remote.appendingPathComponent("data.bin"))
            let site = try folder("site", in: f.remote)
            try Data("keep".utf8).write(to: site.appendingPathComponent("index.html"))
            let alias = f.remote.appendingPathComponent("alias.bin")
            try fileManager.createSymbolicLink(atPath: alias.path, withDestinationPath: "data.bin")
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("www").path, withDestinationPath: "site")
            try fileManager.createSymbolicLink(atPath: f.remote.appendingPathComponent("broken").path, withDestinationPath: "missing.bin")

            let destination = try folder("download", in: f.local)
            let results = try await copy(f, sources: [URL(fileURLWithPath: RemotePath.child(f.root, "alias.bin"))],
                                         target: destination, upload: false)
            XCTAssertEqual(results.map(\.outcome), [.copied], label)
            let downloaded = destination.appendingPathComponent("alias.bin")
            XCTAssertEqual(try fileManager.attributesOfItem(atPath: downloaded.path)[.type] as? FileAttributeType, .typeRegular, label)
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: downloaded)), SHA256.hash(data: payload), label)
            XCTAssertEqual(try fileManager.destinationOfSymbolicLink(atPath: alias.path), "data.bin", label)

            for (name, key) in [("www", "remote.link.targetIsFolder"), ("broken", "remote.link.targetNotFile")] {
                do {
                    _ = try await copy(f, sources: [URL(fileURLWithPath: RemotePath.child(f.root, name))], target: destination, upload: false)
                    XCTFail("\(label): \(name) must not be downloaded")
                } catch {
                    XCTAssertEqual(error.localizedDescription, L10n.string(key, name), label)
                }
            }
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: destination.path), ["alias.bin"], label)
            // A server without MLSD cannot plan a deletion at all.
            guard !noMLSD else { continue }

            let engine = RemoteTransferEngine(service: f.service)
            let plan = try await engine.remoteTree([RemotePath.child(f.root, "www")], forDeletion: true)
            XCTAssertEqual(plan.map(\.path), [RemotePath.child(f.root, "www")], label)
            try await engine.delete(plan)
            XCTAssertFalse((try? fileManager.destinationOfSymbolicLink(atPath: f.remote.appendingPathComponent("www").path)) != nil, label)
            XCTAssertEqual(try Data(contentsOf: site.appendingPathComponent("index.html")), Data("keep".utf8), label)
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: site.path), ["index.html"], label)
        }
    }

    /// #190 keeps #44: only a selected link is followed. A link to a regular file inside a
    /// downloaded folder is still refused, and nothing is published.
    func testFolderDownloadStillRefusesANestedLinkToAFile() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind); defer { f.stop() }
            let fileManager = FileManager.default
            try Data("data".utf8).write(to: f.remote.appendingPathComponent("data.bin"))
            let tree = try folder("tree", in: f.remote)
            try Data("plain".utf8).write(to: tree.appendingPathComponent("plain.txt"))
            try fileManager.createSymbolicLink(atPath: tree.appendingPathComponent("alias.bin").path, withDestinationPath: "../data.bin")
            let destination = try folder("download", in: f.local)
            do {
                _ = try await copy(f, sources: [URL(fileURLWithPath: RemotePath.child(f.root, "tree"))], target: destination, upload: false)
                XCTFail("\(kind): a nested link must not be followed")
            } catch {
                XCTAssertEqual(error.localizedDescription,
                               RemoteTransferError.unsupportedEntry(RemotePath.child(RemotePath.child(f.root, "tree"), "alias.bin")).localizedDescription, kind)
            }
            XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: destination.path), [], kind)
        }
    }

    func testChangedDeletionPlanAndUnsafeFolderReplacementAreRejected() async throws {
        for kind in protocols {
            let f = try await fixture(kind); defer { f.stop() }
            let source = try makeTree(in: f.local)
            let remote = try folder(source.lastPathComponent, in: f.remote)
            let sentinel = remote.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: sentinel)
            do {
                _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, conflict: { _ in CopyConflictDecision(choice: .replace) })
                XCTFail("Remote folder replacement has no safe rollback")
            } catch {}
            let engine = RemoteTransferEngine(service: f.service)
            let plan = try await engine.remoteTree([f.root + "/" + source.lastPathComponent], forDeletion: true)
            try Data("new".utf8).write(to: remote.appendingPathComponent("new.txt"))
            do { try await engine.delete(plan); XCTFail("Changed tree needs fresh confirmation") } catch {}
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        }
    }

    func testMaliciousServerNamesAreRejectedBeforeDerivingAChildPath() async throws {
        for name in ["..", ".", "../escape", "/absolute", "a/b", "a\\b", "bad\0name", "bad\nname"] {
            let service = MaliciousRemoteService(name: name)
            do { _ = try await RemoteTransferEngine(service: service).remoteTree(["/root"]); XCTFail(name) } catch {}
            let count = await service.statCount
            XCTAssertEqual(count, 1, "Only the root may be inspected")
        }
    }

    func testConnectionLossMidStreamPreservesSourcesAndPublishesNoPartialRoot() async throws {
        for kind in protocols {
            for uploading in [true, false] {
                let f = try await fixture(kind, slow: true); defer { f.stop() }
                let source = (uploading ? f.local : f.remote).appendingPathComponent("disconnect.bin")
                try Data(repeating: 0x77, count: 16 * 1024 * 1024).write(to: source)
                let earlier = f.local.appendingPathComponent("earlier.txt")
                if uploading { try Data("published first".utf8).write(to: earlier) }
                let relay = RemoteCancellationRelay()
                relay.install { f.interrupt() }
                do {
                    _ = try await copy(f, sources: uploading ? [earlier, source] : [URL(fileURLWithPath: RemotePath.child(f.root, source.lastPathComponent))],
                        target: uploading ? URL(fileURLWithPath: f.root) : f.local, upload: uploading, progress: { value in
                            if let bytes = value.completedBytes, bytes > 128 * 1024, bytes < (value.totalBytes ?? 0) { relay.cancel() }
                        })
                    XCTFail("Connection loss must fail: \(kind) \(uploading)")
                } catch {
                    XCTAssertFalse(error.localizedDescription.isEmpty)
                    if uploading {
                        XCTAssertEqual((error as? RemoteCopyExecutionFailure)?.results.first?.source, earlier)
                        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("earlier.txt")), Data("published first".utf8))
                    }
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: (uploading ? f.remote : f.local).appendingPathComponent(source.lastPathComponent).path))
                if !uploading { XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.local.path).contains { $0.hasPrefix(".RangeCommander") }) }
                XCTAssertEqual(try Data(contentsOf: source).count, 16 * 1024 * 1024)
            }
        }
    }

    func testFailedRemoteQueueItemContinuesWithLocalCopyAndHasNoPauseOrRetry() async throws {
        let f = try await fixture("ftp"); defer { f.stop() }
        let defaults = try! isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let source = f.local.appendingPathComponent("local.txt")
        try Data("queued local copy".utf8).write(to: source)
        let target = try folder("target", in: f.local)
        let request = RemoteCopyRequest(service: f.service, uploading: false,
            paths: [URL(fileURLWithPath: "/missing.txt")], target: target, location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1", port: f.ftp!.port),
            localIdentities: [try FileObjectIdentity.capture(at: target)], sourceTabID: UUID(), destinationTabID: UUID())
        model.startFileOperation(QueuedFileOperation(kind: .copy, sources: request.paths, targetDirectory: target, remoteCopy: request))
        XCTAssertNil(model.mutationState?.transferPause)
        XCTAssertTrue(model.canEnqueueFileOperation)
        model.queuedFileOperations.append(QueuedFileOperation(kind: .copy, sources: [source], targetDirectory: target))
        try await awaitState(of: model, description: "remote transfer queue finished", timeout: 10) {
            model.mutationState == nil
        }
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.failed, .completed])
        XCTAssertNil(model.completedTransfers.first?.retryIntent)
        XCTAssertTrue(model.completedTransfers[0].detail.contains("ftp://127.0.0.1:\(f.ftp!.port)/missing.txt"))
        // #243: the failed row shows the short form of a completed one; the full paths stay in the detail.
        let compact = try XCTUnwrap(model.completedTransfers[0].compactDetail)
        XCTAssertTrue(compact.hasSuffix(" — missing.txt → target"), compact)
        XCTAssertFalse(compact.contains(target.path), compact)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(source.lastPathComponent)), Data("queued local copy".utf8))
    }

    func testCancellingQueuedSFTPListingDoesNotDiscardActiveTransferConnection() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let server = try XCTUnwrap(f.sftp)
        let source = f.remote.appendingPathComponent("large.bin")
        try Data(repeating: 0x41, count: 8 * 1024 * 1024).write(to: source)
        let stalled = expectation(description: "SFTP download started, server paused")
        let relay = RemoteCancellationRelay()
        relay.install { server.pauseChildren(); stalled.fulfill() }
        let read = Task {
            try await NetworkTransferProgress.$current.withValue({ bytes in if bytes > 128 * 1024 { relay.cancel() } }) {
                try await f.service.read(source.path, to: f.local.appendingPathComponent("download.bin"), quarantine: f.service.quarantine)
            }
        }
        await fulfillment(of: [stalled], timeout: 5)
        let sftpService = try XCTUnwrap(f.sftpService)
        let queued = expectation(description: "queued SFTP listing registered")
        await sftpService.setOperationQueuedObserverForTesting { queued.fulfill() }
        let listing = Task { try await f.service.list(f.root) }
        await fulfillment(of: [queued], timeout: 5)
        listing.cancel()
        server.resumeChildren()
        try await read.value
        do { _ = try await listing.value; XCTFail("Queued listing must cancel") } catch { XCTAssertTrue(error is CancellationError) }
        let next = try await f.service.stat(source.path)
        XCTAssertEqual(next?.size, 8 * 1024 * 1024)
        XCTAssertEqual(try Data(contentsOf: f.local.appendingPathComponent("download.bin")), try Data(contentsOf: source))
    }

    func testTreeDeleteAndDownloadStopBeforeAnyChangeAtAFolderWithASkippedName() async throws {
        for kind in protocols {
            let f = try await fixture(kind, rawPercentNames: true); defer { f.stop() }
            let tree = try folder("tree", in: f.remote)
            try Data("keep".utf8).write(to: tree.appendingPathComponent("good.txt"))
            // FTP lists "caf%E9.txt" as the Latin-1 bytes of "café.txt", which are not UTF-8.
            // APFS stores only UTF-8 names, so the SFTP fixture uses a control character.
            let badNames = kind == "sftp" ? ["bad\u{7}name.txt"] : ["caf%E9.txt", "bad\u{7}name.txt"]
            for name in badNames { try Data("skipped".utf8).write(to: tree.appendingPathComponent(name)) }
            let treePath = RemotePath.child(f.root, "tree")
            let before = try FileManager.default.contentsOfDirectory(atPath: tree.path).sorted()

            do {
                _ = try await RemoteTransferEngine(service: f.service).remoteTree([treePath], forDeletion: true)
                XCTFail("\(kind): a tree with a skipped name is not complete")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(treePath), "\(kind): \(error.localizedDescription)")
            }
            let destination = try folder("download", in: f.local)
            do {
                _ = try await copy(f, sources: [URL(fileURLWithPath: treePath)], target: destination, upload: false)
                XCTFail("\(kind): a tree with a skipped name must not be downloaded")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(treePath), "\(kind): \(error.localizedDescription)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tree.path).sorted(), before, kind)
            XCTAssertEqual(try Data(contentsOf: tree.appendingPathComponent("good.txt")), Data("keep".utf8), kind)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], kind)
        }
    }

    func testASCIIUploadCommandSequence() async throws {
        let f = try await fixture("ftp"); defer { f.stop() }
        let server = try XCTUnwrap(f.ftp)
        _ = try await f.service.list(f.root)
        let before = server.commands.count
        let source = f.local.appendingPathComponent("plain.txt")
        try Data("plain".utf8).write(to: source)
        _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true)
        XCTAssertEqual(Array(server.commands.dropFirst(before)), [
            "MLST", "EPSV", "MLSD", "EPSV", "TYPE", "STOR", "EPSV", "TYPE", "MLSD",
            "RNFR", "RNTO", "FEAT", "MFMT", "MFMT-TARGET /plain.txt"
        ])
    }

    /// #263: macOS lists the local "é.txt" in NFD (65 CC 81). A byte-exact server folder that
    /// already holds "é.txt" in NFC (C3 A9) must get a conflict with that item, never a twin.
    func testUploadOfNFDNameOffersConflictWithNFCNameOnServer() async throws {
        let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
        let nfc = Data([0xC3, 0xA9]) + Data(".txt".utf8), nfd = Data([0x65, 0xCC, 0x81]) + Data(".txt".utf8)
        try Data("server".utf8).write(to: f.remote.appendingPathComponent("%C3%A9.txt"))
        try Data("local copy".utf8).write(to: f.local.appendingPathComponent("\u{E9}.txt"))
        let source = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: f.local, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(Data(source.lastPathComponent.utf8), nfd, "macOS lists the local name in NFD")
        func serverNames() throws -> [Data] {
            try FileManager.default.contentsOfDirectory(atPath: f.remote.path).map { name in
                guard name.contains("%") else { return Data(name.utf8) }
                var bytes = Data(), scalars = Array(name.utf8)[...]
                while let first = scalars.first {
                    if first == UInt8(ascii: "%"), scalars.count >= 3, let byte = UInt8(String(decoding: scalars.dropFirst().prefix(2), as: UTF8.self), radix: 16) {
                        bytes.append(byte); scalars = scalars.dropFirst(3)
                    } else { bytes.append(first); scalars = scalars.dropFirst() }
                }
                return bytes
            }
        }
        let offered = CopyConflictPromptRecorder()
        _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, conflict: { info in
            offered.append(source: info.source, destination: info.source,
                           choice: Data(RemotePath.name(info.destination.path).utf8) == nfc ? "nfc" : "other")
            return CopyConflictDecision(choice: .skip)
        })
        XCTAssertFalse(try serverNames().contains(nfd), "The upload created a twin of the NFC name")
        XCTAssertEqual(offered.values.map(\.choice), ["nfc"], "The conflict names the server's item")
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("%C3%A9.txt")), Data("server".utf8))
    }

    // APFS (also under ProFTPD and OpenSSH) cannot store both forms together.
    // The Python server maps each byte to %XX before APFS sees a new non-ASCII name.
    private func rawName(_ name: String) -> String {
        name.utf8.map { String(format: "%%%02X", $0) }.joined()
    }

    func testCanonicalFTPFileConflictsAndMove() async throws {
        for (choice, move) in [(CopyConflictChoice.skip, false), (.cancel, false), (.keepBoth, false),
                               (.replace, false), (.replace, true)] {
            let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp)
            let nfc = "\u{E9}.txt", nfd = "e\u{301}.txt"
            let old = f.remote.appendingPathComponent(rawName(nfc))
            let occupied = f.remote.appendingPathComponent(rawName("\u{E9} (2).txt"))
            let kept = f.remote.appendingPathComponent(rawName("e\u{301} (3).txt"))
            let source = f.local.appendingPathComponent(nfd)
            try Data("old".utf8).write(to: old)
            try Data("other".utf8).write(to: occupied)
            try Data("new content".utf8).write(to: source)
            let before = try Set(FileManager.default.contentsOfDirectory(atPath: f.remote.path))
            let offered = CopyConflictPromptRecorder()
            do {
                _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, move: move, conflict: { info in
                    offered.append(source: info.source, destination: info.destination, choice: info.destination.path)
                    return CopyConflictDecision(choice: choice)
                })
                XCTAssertNotEqual(choice, .cancel)
            } catch let failure as RemoteCopyExecutionFailure {
                XCTAssertEqual(choice, .cancel, failure.message)
                XCTAssertTrue(failure.wasCancelled)
            }
            XCTAssertEqual(offered.values.map { Data($0.choice.utf8) }, [Data(("/" + nfc).utf8)])
            XCTAssertEqual(try Data(contentsOf: old), Data((choice == .replace ? "new content" : "old").utf8))
            XCTAssertEqual(try Data(contentsOf: occupied), Data("other".utf8))
            XCTAssertEqual(FileManager.default.fileExists(atPath: source.path), !move)
            let after = try Set(FileManager.default.contentsOfDirectory(atPath: f.remote.path))
            XCTAssertEqual(after, choice == .keepBoth ? before.union([kept.lastPathComponent]) : before)
            let published = server.pathCommands.filter { $0.hasPrefix("RNTO ") }.map { Data($0.utf8) }
            switch choice {
            case .keepBoth:
                XCTAssertEqual(try Data(contentsOf: kept), Data("new content".utf8))
                XCTAssertEqual(published, [Data("RNTO /e\u{301} (3).txt".utf8)])
            case .replace:
                XCTAssertEqual(published, [Data(("RNTO /" + nfc).utf8)])
                XCTAssertEqual(server.modificationTimeTargets.map { Data($0.utf8) }, [Data(("/" + nfc).utf8)])
                if move {
                    // F6 verifies the published target before removing the source.
                    XCTAssertEqual(server.pathCommands.last.map { Data($0.utf8) }, Data(("MLST /" + nfc).utf8))
                }
            default:
                XCTAssertTrue(published.isEmpty)
                XCTAssertFalse(server.commands.contains("STOR"))
            }
        }
    }

    func testCanonicalFTPDirectoryConflict() async throws {
        let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
        let old = try folder(rawName("\u{E9}"), in: f.remote)
        let source = try folder("e\u{301}", in: f.local)
        try Data("old".utf8).write(to: old.appendingPathComponent("file"))
        try Data("new".utf8).write(to: source.appendingPathComponent("file"))
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: f.remote.path))
        for choice in [CopyConflictChoice.skip, .keepBoth] {
            let result = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, conflict: { info in
                XCTAssertEqual(Data(info.destination.path.utf8), Data("/\u{E9}".utf8))
                return CopyConflictDecision(choice: choice)
            })
            XCTAssertEqual(result.first?.outcome, choice == .skip ? .skipped : .keptBoth)
            let kept = rawName("e\u{301} (2)")
            let after = try Set(FileManager.default.contentsOfDirectory(atPath: f.remote.path))
            XCTAssertEqual(after, choice == .skip ? before : before.union([kept]))
            XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("file")), Data("old".utf8))
            if choice == .keepBoth {
                XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(kept + "/file")), Data("new".utf8))
            }
        }
    }

    func testCanonicalMutationsAndExistingTwins() async throws {
        let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
        let server = try XCTUnwrap(f.ftp)
        let nfc = "\u{E9}", nfd = "e\u{301}"
        let original = f.remote.appendingPathComponent(rawName(nfc))
        let other = f.remote.appendingPathComponent("other")
        try Data("one".utf8).write(to: original)
        try Data("two".utf8).write(to: other)
        do {
            try await f.service.createUserDirectory(named: nfd, in: f.root)
            XCTFail("Created a twin")
        } catch FTPConnectionError.remoteNameCollision(let name) {
            XCTAssertEqual(Data(name.utf8), Data(nfc.utf8))
        }
        do {
            try await f.service.renameUserItem("/other", to: nfd, in: f.root)
            XCTFail("Renamed onto a twin")
        } catch SFTPConnectionError.destinationAlreadyExists {}
        let twin = f.remote.appendingPathComponent(rawName(nfd))
        try Data("three".utf8).write(to: twin)
        let source = f.local.appendingPathComponent(nfd)
        try Data("new".utf8).write(to: source)
        do {
            _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true)
            XCTFail("Accepted an ambiguous target")
        } catch let failure as RemoteCopyExecutionFailure {
            XCTAssertEqual(failure.message, RemoteTransferError.ambiguousNames.localizedDescription)
        }
        XCTAssertFalse(server.commands.contains { ["MKD", "RNFR", "RNTO", "STOR"].contains($0) })
        XCTAssertEqual(try Data(contentsOf: original), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: other), Data("two".utf8))
        XCTAssertEqual(try Data(contentsOf: twin), Data("three".utf8))
    }

    func testCanonicalRenameCanChangeItsOwnSpelling() async throws {
        let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
        let nfc = "\u{E9}", nfd = "e\u{301}"
        let original = f.remote.appendingPathComponent(rawName(nfc))
        try Data("same".utf8).write(to: original)
        try await f.service.renameUserItem("/" + nfc, to: nfd, in: f.root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(rawName(nfd))), Data("same".utf8))
    }

    func testCanonicalSFTPTwinListingStopsBeforeStat() async throws {
        // OpenSSH on APFS cannot represent this pair. Inject both wire spellings
        // at the transfer boundary and require refusal even before a target stat.
        let f = try await fixture("sftp"); defer { f.stop() }
        let source = f.local.appendingPathComponent("e\u{301}")
        try Data("local".utf8).write(to: source)
        let service = MaliciousRemoteService(name: "\u{E9}", additionalNames: ["e\u{301}"])
        do {
            _ = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, through: service)
            XCTFail("Accepted an ambiguous listing")
        } catch let failure as RemoteCopyExecutionFailure {
            XCTAssertEqual(failure.message, RemoteTransferError.ambiguousNames.localizedDescription)
        }
        let count = await service.statCount
        XCTAssertEqual(count, 0)
    }

    func testCanonicalLookupIsSharedAcrossCopyAndMoveRoots() async throws {
        for move in [false, true] {
            let f = try await fixture("ftp", rawPercentNames: true); defer { f.stop() }
            let server = try XCTUnwrap(f.ftp)
            let names = ["e\u{301}.txt", "a\u{301}.txt"]
            let sources = names.map { f.local.appendingPathComponent($0) }
            for source in sources { try Data(source.lastPathComponent.utf8).write(to: source) }
            _ = try await f.service.list(f.root)
            let before = server.listingCommandCount
            _ = try await copy(f, sources: sources, target: URL(fileURLWithPath: f.root), upload: true, move: move)
            // One sibling lookup plus the existing checks before STOR and RNTO for each file.
            XCTAssertEqual(server.listingCommandCount - before, 1 + 2 * sources.count)
            for name in names {
                XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(rawName(name))), Data(name.utf8))
            }
        }
    }

    func testCanonicalSFTPReplacement() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let nfc = "\u{E9}.txt", nfd = "e\u{301}.txt"
        let source = f.local.appendingPathComponent(nfd)
        try Data("old".utf8).write(to: source)
        // Seed via OpenSSH so Foundation cannot decompose the remote path.
        try await f.service.write(source, to: RemotePath.child(f.root, nfc))
        let before = try await f.service.list(f.root)
        XCTAssertEqual(before.filter { $0.name == nfc }.map { Data($0.name.utf8) }, [Data(nfc.utf8)])
        let other = f.remote.appendingPathComponent("other")
        try Data("untouched".utf8).write(to: other)
        do {
            try await f.service.createUserDirectory(named: nfd, in: f.root)
            XCTFail("Created a twin")
        } catch FTPConnectionError.remoteNameCollision(let name) {
            XCTAssertEqual(Data(name.utf8), Data(nfc.utf8))
        }
        do {
            try await f.service.renameUserItem(other.path, to: nfd, in: f.root)
            XCTFail("Renamed onto a twin")
        } catch SFTPConnectionError.destinationAlreadyExists {}
        XCTAssertEqual(try Data(contentsOf: other), Data("untouched".utf8))
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(nfc)), Data("old".utf8))
        try Data("changed".utf8).write(to: source)
        let result = try await copy(f, sources: [source], target: URL(fileURLWithPath: f.root), upload: true, conflict: { info in
            XCTAssertEqual(Data(info.destination.lastPathComponent.utf8), Data(nfc.utf8))
            return CopyConflictDecision(choice: .replace)
        })
        XCTAssertEqual(result.first?.outcome, .replaced)
        let after = try await f.service.list(f.root)
        XCTAssertEqual(after.filter { $0.name == nfc }.map { Data($0.name.utf8) }, [Data(nfc.utf8)])
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent(nfc)), Data("changed".utf8))
    }

    /// #263 with #190: a panel entered through a link to a folder has the link as its path.
    /// The sibling lookup for a non-ASCII name lists that folder, as the panel did.
    func testCanonicalSiblingLookupInAFolderEnteredThroughALink() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        let nfc = "\u{E9}.txt", nfd = "e\u{301}.txt"
        let site = try folder("site", in: f.remote)
        try FileManager.default.createSymbolicLink(atPath: f.remote.appendingPathComponent("www").path, withDestinationPath: "site")
        let linked = RemotePath.child(f.root, "www")
        let source = f.local.appendingPathComponent(nfd)
        try Data("server".utf8).write(to: source)
        // Seed via OpenSSH so Foundation cannot decompose the remote name.
        try await f.service.write(source, to: RemotePath.child(linked, nfc))
        try Data("plain".utf8).write(to: site.appendingPathComponent("plain"))
        try Data("local".utf8).write(to: source)

        let offered = CopyConflictPromptRecorder()
        let result = try await copy(f, sources: [source], target: URL(fileURLWithPath: linked), upload: true, conflict: { info in
            offered.append(source: info.source, destination: info.source,
                           choice: Data(RemotePath.name(info.destination.path).utf8) == Data(nfc.utf8) ? "nfc" : "other")
            return CopyConflictDecision(choice: .skip)
        })
        XCTAssertEqual(result.first?.outcome, .skipped)
        XCTAssertEqual(offered.values.map(\.choice), ["nfc"])
        try await f.service.createUserDirectory(named: "\u{F1}", in: linked)
        try await f.service.renameUserItem(RemotePath.child(linked, "plain"), to: "\u{FC}", in: linked)
        // Read the bytes over SFTP from the real folder: tree listings never follow a link (#44).
        let names = try await f.service.list(RemotePath.child(f.root, "site")).map { Data($0.name.utf8) }
        XCTAssertEqual(Set(names), [Data(nfc.utf8), Data("\u{F1}".utf8), Data("\u{FC}".utf8)])
        XCTAssertEqual(try Data(contentsOf: site.appendingPathComponent(nfc)), Data("server".utf8))
    }

    func testSFTPUploadRequestsLocalPermissionBitsUnderTheServerUmask() async throws {
        // The fixture's sftp-server runs with umask 022.
        let f = try await fixture("sftp"); defer { f.stop() }
        let site = try folder("site", in: f.local)
        var expected: [String: mode_t] = ["": 0o750]
        func file(_ relative: String, _ mode: mode_t, expecting remote: mode_t) throws {
            let url = site.appendingPathComponent(relative)
            try Data(relative.utf8).write(to: url)
            XCTAssertEqual(chmod(url.path, mode), 0, relative)
            expected[relative] = remote
        }
        try file("public.html", 0o644, expecting: 0o644)
        try file("private.txt", 0o600, expecting: 0o600)
        try file("script.sh", 0o755, expecting: 0o755)
        try file("shared.txt", 0o666, expecting: 0o644)
        try file("setuid.bin", 0o4775, expecting: 0o755)
        _ = try folder("open", in: site)
        try file("open/inner.txt", 0o640, expecting: 0o640)
        XCTAssertEqual(chmod(site.appendingPathComponent("open").path, 0o777), 0)
        expected["open"] = 0o755
        _ = try folder("locked", in: site)
        try file("locked/inner.txt", 0o644, expecting: 0o644)
        // Without owner write the staged folder could not be filled; the owner keeps rwx.
        XCTAssertEqual(chmod(site.appendingPathComponent("locked").path, 0o555), 0)
        defer { _ = chmod(site.appendingPathComponent("locked").path, 0o755) }
        expected["locked"] = 0o755
        XCTAssertEqual(chmod(site.path, 0o750), 0)
        let single = f.local.appendingPathComponent("single.txt")
        try Data("single".utf8).write(to: single)
        XCTAssertEqual(chmod(single.path, 0o600), 0)

        _ = try await copy(f, sources: [site, single], target: URL(fileURLWithPath: f.root), upload: true)

        let remoteSite = f.remote.appendingPathComponent("site")
        for (relative, mode) in expected {
            let url = relative.isEmpty ? remoteSite : remoteSite.appendingPathComponent(relative)
            XCTAssertEqual(String(try permissions(url), radix: 8), String(mode, radix: 8), relative)
        }
        XCTAssertEqual(try permissions(f.remote.appendingPathComponent("single.txt")), 0o600)
        XCTAssertEqual(try Data(contentsOf: remoteSite.appendingPathComponent("locked/inner.txt")), Data("locked/inner.txt".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.remote.path).contains { $0.hasPrefix(".RangeCommander-upload-") })
    }

    func testSFTPNewFolderLetsTheServerUmaskDecide() async throws {
        let f = try await fixture("sftp"); defer { f.stop() }
        try await f.service.mkdir(RemotePath.child(f.root, "New Folder"))
        XCTAssertEqual(String(try permissions(f.remote.appendingPathComponent("New Folder")), radix: 8), "755")
    }

    /// #215: an upload keeps the local modification time of every file, set on its final name.
    func testUploadKeepsTheLocalModificationTimeOfEveryFile() async throws {
        let old: time_t = 981_173_106 // 2001-02-03 04:05:06 UTC
        for kind in protocols {
            let f = try await fixture(kind); defer { f.stop() }
            let site = try folder("dated", in: f.local)
            let sub = try folder("sub", in: site)
            let single = f.local.appendingPathComponent("single file.txt")
            for file in [site.appendingPathComponent("a.txt"), sub.appendingPathComponent("b.txt"), single] {
                try Data(file.lastPathComponent.utf8).write(to: file)
                try setModified(file, old)
            }
            _ = try await copy(f, sources: [site, single], target: URL(fileURLWithPath: f.root), upload: true)
            let second = f.local.appendingPathComponent("second.txt")
            try Data("second".utf8).write(to: second)
            try setModified(second, old)
            _ = try await copy(f, sources: [second], target: URL(fileURLWithPath: f.root), upload: true)

            let uploaded = ["dated/a.txt", "dated/sub/b.txt", "single file.txt", "second.txt"]
            for relative in uploaded {
                XCTAssertEqual(try modified(f.remote.appendingPathComponent(relative)), old, "\(kind) \(relative)")
            }
            if let server = f.ftp {
                // MFMT goes to each final name, after the rename from the staging name, over the one connection.
                XCTAssertEqual(server.modificationTimeTargets.sorted(), uploaded.map { "/" + $0 }.sorted(), kind)
                XCTAssertEqual(server.commands.filter { $0 == "FEAT" }.count, 1, "\(kind): \(server.commands)")
                XCTAssertEqual(server.controlConnectionCount, 1, "\(kind): \(server.commands)")
            }
        }
    }

    func testFTPTimeConfirmationAndWarningDependOnMFMTOutcome() async throws {
        for expected in [RemoteFileTime.kept, .unsupported, .notKept] {
            let f = try await fixture("ftp", noMFMT: expected == .unsupported, timesFail: expected == .notKept)
            defer { f.stop() }
            let file = f.local.appendingPathComponent("time.txt")
            try Data("time".utf8).write(to: file)
            let engine = RemoteTransferEngine(service: f.service)
            let request = RemoteCopyRequest(service: f.service, uploading: true, paths: [file], target: URL(fileURLWithPath: f.root),
                location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1"),
                localIdentities: [try FileObjectIdentity.capture(at: file)], sourceTabID: UUID(), destinationTabID: UUID())
            _ = try await engine.copy(request, runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()),
                                      progress: { _ in }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
            let confirmed = await engine.modificationTimesConfirmed
            let warning = await engine.modificationTimesNotKept
            XCTAssertEqual(confirmed, expected == .kept)
            XCTAssertEqual(warning, expected == .notKept)
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("time.txt")), Data("time".utf8))
            let outcome = try await f.service.setModificationTime(Date(), at: RemotePath.child(f.root, "time.txt"))
            XCTAssertEqual(outcome, expected)
        }
    }

    /// #215: without MFMT in FEAT the step is skipped silently.
    func testFTPServerWithoutMFMTUploadsWithoutSettingTimesOrANote() async throws {
        let f = try await fixture("ftp", noMFMT: true); defer { f.stop() }
        let server = try XCTUnwrap(f.ftp)
        let site = try folder("site", in: f.local)
        for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: site.appendingPathComponent(name)) }
        let row = try await uploadThroughModel(f, sources: [site], scheme: .ftp)
        XCTAssertEqual(row.outcome, .completed, row.detail)
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("site/b.txt")), Data("b.txt".utf8))
        XCTAssertFalse(server.commands.contains("MFMT"), "\(server.commands)")
        XCTAssertFalse(row.detail.contains(L10n.string("remote.transfer.timesNotKept")), row.detail)
        XCTAssertFalse((row.compactDetail ?? "").contains(L10n.string("remote.transfer.timesNotKept")))
        XCTAssertEqual(server.controlConnectionCount, 1, "\(server.commands)")
    }

    /// #215: a time that cannot be set leaves the upload published, with one note for the operation.
    func testUnsetModificationTimesLeaveTheUploadPublishedWithOneNote() async throws {
        for kind in ["ftp", "sftp"] {
            let f = try await fixture(kind, timesFail: true); defer { f.stop() }
            let site = try folder("site", in: f.local)
            for name in ["a.txt", "b.txt", "c.txt"] { try Data(name.utf8).write(to: site.appendingPathComponent(name)) }
            let single = f.local.appendingPathComponent("single.txt")
            try Data("single".utf8).write(to: single)
            let row = try await uploadThroughModel(f, sources: [site, single], scheme: kind == "ftp" ? .ftp : .sftp)
            XCTAssertEqual(row.outcome, .completed, "\(kind): \(row.detail)")
            for name in ["a.txt", "b.txt", "c.txt"] {
                XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("site/" + name)), Data(name.utf8), kind)
            }
            XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("single.txt")), Data("single".utf8), kind)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.remote.path).contains { $0.hasPrefix(".RangeCommander-upload-") }, kind)
            let note = L10n.string("remote.transfer.timesNotKept")
            XCTAssertEqual(row.detail.components(separatedBy: note).count - 1, 1, "\(kind): \(row.detail)")
            XCTAssertEqual((row.compactDetail ?? "").components(separatedBy: note).count - 1, 1, "\(kind): \(row.compactDetail ?? "")")
            if let server = f.ftp {
                XCTAssertEqual(server.modificationTimeTargets.count, 4, "\(server.commands)")
                // A refused MFMT keeps the session's connection.
                XCTAssertEqual(server.controlConnectionCount, 1, "\(server.commands)")
            }
        }
    }

    /// #215: cancelling while the times are set is a cancellation, not a time that was not kept.
    func testCancellingWhileSettingModificationTimesIsACancellation() async throws {
        let f = try await fixture("ftp"); defer { f.stop() }
        let site = try folder("site", in: f.local)
        for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: site.appendingPathComponent(name)) }
        let after = RemoteCancellationRelay()
        let service = InterruptedRemoteService(inner: f.service, after: after)
        let engine = RemoteTransferEngine(service: service)
        let request = RemoteCopyRequest(service: service, uploading: true, paths: [site], target: URL(fileURLWithPath: f.root),
            location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1"),
            localIdentities: [try FileObjectIdentity.capture(at: site)], sourceTabID: UUID(), destinationTabID: UUID())
        let task = Task {
            try await engine.copy(request, runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()),
                                  progress: { _ in }, conflict: { _ in CopyConflictDecision(choice: .cancel) })
        }
        after.install { task.cancel() }
        do {
            _ = try await task.value
            XCTFail("The upload was cancelled")
        } catch let failure as RemoteCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancelled, failure.message)
            // The rename had published the folder; it is a result, not a rolled-back upload.
            XCTAssertEqual(failure.results.map(\.destination.lastPathComponent), ["site"])
        }
        XCTAssertTrue(after.wasRequested)
        let notKept = await engine.modificationTimesNotKept
        XCTAssertFalse(notKept)
        XCTAssertEqual(try Data(contentsOf: f.remote.appendingPathComponent("site/b.txt")), Data("b.txt".utf8))
    }

    private func uploadThroughModel(_ f: Fixture, sources: [URL], scheme: RemoteProtocol) async throws -> CompletedTransfer {
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let port = f.ftp?.port ?? f.sftp?.port ?? 0
        let target = URL(fileURLWithPath: f.root)
        let request = RemoteCopyRequest(service: f.service, uploading: true, paths: sources, target: target,
            location: try RemoteLocation(scheme: scheme, host: "127.0.0.1", port: port),
            localIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) }, sourceTabID: UUID(), destinationTabID: UUID())
        model.startFileOperation(QueuedFileOperation(kind: .copy, sources: sources, targetDirectory: target, remoteCopy: request))
        try await awaitState(of: model, description: "remote upload finished", timeout: 20) { model.mutationState == nil }
        return try XCTUnwrap(model.completedTransfers.last)
    }

    private func setModified(_ url: URL, _ seconds: time_t) throws {
        var times = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
        guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func modified(_ url: URL) throws -> time_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mtimespec.tv_sec
    }

    private func permissions(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mode & 0o7777
    }

    private func copy(_ f: Fixture, sources: [URL], target: URL, upload: Bool, move: Bool = false, through wrapper: (any RemoteTransferService)? = nil,
                      progress: @escaping @Sendable (FileOperationProgress) -> Void = { _ in },
                      conflict: @escaping RemoteConflictResolver = { _ in CopyConflictDecision(choice: .cancel) }) async throws -> [CopyItemResult] {
        let service = wrapper ?? f.service
        let request = RemoteCopyRequest(service: service, uploading: upload, paths: sources, target: target,
            location: try RemoteLocation(scheme: .ftp, host: "127.0.0.1"),
            localIdentities: try (upload ? sources : [target]).map { try FileObjectIdentity.capture(at: $0) }, sourceTabID: UUID(), destinationTabID: UUID(), isMove: move)
        return try await RemoteTransferEngine(service: service).copy(request, runner: SafeFileOperations(history: OperationHistory(), calls: isolatedTrashCalls()), progress: progress, conflict: conflict)
    }
    private func makeTree(in directory: URL) throws -> URL {
        let root = try folder("Strom žluťoučký", in: directory)
        let sub = try folder("podsložka", in: root)
        _ = try folder("prázdná", in: sub)
        try Data((0..<(512 * 1024)).map { UInt8($0 % 251) }).write(to: sub.appendingPathComponent(String(repeating: "x", count: 180) + "-č.txt"))
        try Data("hello".utf8).write(to: root.appendingPathComponent("ahoj.txt"))
        return root
    }
    private func folder(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    private func tree(_ root: URL) throws -> [String: String] {
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
        var result: [String: String] = [:]
        for case let url as URL in enumerator {
            let relative = String(url.path.dropFirst(root.path.count))
            let info = try RemoteTransferEngine.localInfo(url)
            result[relative] = info.isDirectory ? "directory" : SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }
    private struct Fixture {
        let service: any RemoteTransferService
        let root: String
        let local: URL
        let remote: URL
        let ftp: FTPTestServer?
        let sftp: SFTPTestServer?
        let sftpService: SFTPConnectionService?
        var proftpd: ProFTPDTestServer?
        var commandRecorder: (any FTPCommandRecorder)? {
            if let ftp { return ftp }
            return proftpd
        }
        func stop() { ftp?.stop(); sftp?.stop(); proftpd?.stop() }
        func interrupt() { ftp?.interrupt(); sftp?.interrupt() }
    }
    private func attach(_ f: Fixture, to panel: PanelModel) throws {
        if let service = f.sftpService, let server = f.sftp {
            panel.attachSFTP(service: service, location: try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: server.port, path: server.remote.path))
        } else {
            let transfer = try XCTUnwrap(f.service as? FTPTransferService)
            panel.attachFTPReadOnly(service: transfer.service, location: transfer.session.location, session: transfer.session)
        }
    }
    private func fixture(_ kind: String, slow: Bool = false, rawPercentNames: Bool = false, noMLSD: Bool = false,
                         noMLST: Bool = false, noMFMT: Bool = false, timesFail: Bool = false) async throws -> Fixture {
        if kind == "sftp" {
            // `timesFail`: the server refuses to set attributes on an open file.
            let server = try SFTPTestServer(passphrase: nil, keyType: "ed25519", cipher: nil, deniedRequests: timesFail ? ["fsetstat"] : [])
            let service = SFTPConnectionService(quarantine: .test)
            do { try await service.connect(host: "127.0.0.1", port: server.port, username: server.username, password: "range-commander-synthetic-password", trustedHostKey: server.hostKey, rootPath: server.remote.path) }
            catch { server.stop(); throw error }
            return Fixture(service: SFTPTransferService(service: service), root: server.remote.path, local: server.local, remote: server.remote, ftp: nil, sftp: server, sftpService: service)
        }
        if ProFTPDTestServer.kinds.contains(kind) {
            let server = try ProFTPDTestServer()
            let transfer = try await server.connect(kind)
            return Fixture(service: transfer, root: server.remote.path, local: server.local, remote: server.remote,
                           ftp: nil, sftp: nil, sftpService: nil, proftpd: server)
        }
        let server = try FTPTestServer(payload: Data("seed".utf8), slow: slow, noMLSD: noMLSD, noMLST: noMLST, rawPercentNames: rawPercentNames,
                                       noMFMT: noMFMT, mfmtFails: timesFail)
        try server.start()
        let local = try folder("local", in: URL(fileURLWithPath: server.fixturePath))
        let service = FTPConnectionService(options: FTPConnectionOptions(allowInsecureFTP: true), backend: LibcurlFTPTransportBackend(quarantine: .test, caFileForTesting: server.certificateURL))
        let location = try RemoteLocation(scheme: kind == "ftp" ? .ftp : .ftps, host: "127.0.0.1", port: server.port)
        let session = try await service.connect(to: location, credentials: SessionCredentials(username: "user", password: "test"))
        return Fixture(service: FTPTransferService(service: service, session: session), root: "/", local: local, remote: server.remote, ftp: server, sftp: nil, sftpService: nil)
    }
}

private final class RemoteSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [FileOperationProgress] = []
    func record(_ progress: FileOperationProgress) { lock.lock(); values.append(progress); lock.unlock() }
    var last: FileOperationProgress? { lock.lock(); defer { lock.unlock() }; return values.last }
    var hasIntermediateBytes: Bool { lock.lock(); defer { lock.unlock() }; return values.contains { ($0.completedBytes ?? 0) > 0 && ($0.completedBytes ?? 0) < ($0.totalBytes ?? 0) } }
}
private final class RemoteCancellationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var requested = false
    func install(_ action: @escaping () -> Void) { lock.lock(); self.action = action; let requested = requested; lock.unlock(); if requested { action() } }
    func cancel() { lock.lock(); let first = !requested; requested = true; let action = action; lock.unlock(); if first { action?() } }
    var wasRequested: Bool { lock.lock(); defer { lock.unlock() }; return requested }
}
/// Delegates to another service and runs `after` once, after its first `read` or `remove`,
/// or before its first `setModificationTime`.
private struct InterruptedRemoteService: RemoteTransferService {
    let inner: any RemoteTransferService
    let after: RemoteCancellationRelay
    func list(_ path: String) async throws -> [RemoteEntry] { try await inner.list(path) }
    func stat(_ path: String) async throws -> RemoteEntry? { try await inner.stat(path) }
    var quarantine: FileQuarantineSource { inner.quarantine }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.read(path, to: local, quarantine: quarantine)
        after.cancel()
    }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { try await inner.write(local, to: path) }
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime {
        after.cancel()
        return try await inner.setModificationTime(date, at: path)
    }
    func mkdir(_ path: String) async throws { try await inner.mkdir(path) }
    func mkdir(_ path: String, permissions: mode_t) async throws { try await inner.mkdir(path, permissions: permissions) }
    func rename(_ source: String, to destination: String, replace: Bool) async throws {
        try await inner.rename(source, to: destination, replace: replace)
    }
    func remove(_ path: String, directory: Bool) async throws {
        try await inner.remove(path, directory: directory)
        after.cancel()
    }
    func requireExactLookup() async throws { try await inner.requireExactLookup() }
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry { try await inner.linkedFile(path, link: link) }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        try await inner.readLinkedFile(path, to: local, quarantine: quarantine)
    }
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService {
        InterruptedRemoteService(inner: inner.scoped(folders), after: after)
    }
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry? {
        try await inner.plannedEntry(path, listed: entry)
    }
}
private actor MaliciousRemoteService: RemoteTransferService {
    let names: [String]
    var statCount = 0
    init(name: String, additionalNames: [String] = []) { names = [name] + additionalNames }
    func list(_ path: String) async throws -> [RemoteEntry] {
        names.map { RemoteEntry(name: $0, isDirectory: true, size: nil, modified: nil) }
    }
    func stat(_ path: String) async throws -> RemoteEntry? { statCount += 1; return RemoteEntry(name: "root", isDirectory: true, size: nil, modified: nil) }
    nonisolated var quarantine: FileQuarantineSource { .test }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws { throw CancellationError() }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { throw CancellationError() }
    func mkdir(_ path: String) async throws { throw CancellationError() }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { throw CancellationError() }
    func remove(_ path: String, directory: Bool) async throws { throw CancellationError() }
}

final class ProFTPDFixtureTests: XCTestCase {
    func testServerEnforcesRootOnRawCommands() throws {
        let server = try ProFTPDTestServer()
        defer { server.stop() }
        let session = try server.login()
        let payload = Data("fixture".utf8)
        let inside = server.remote.appendingPathComponent("inside")
        XCTAssertTrue(try session.command("MKD " + inside.path).hasPrefix("257 "))
        let file = inside.appendingPathComponent("probe")
        XCTAssertTrue(try session.store(file.path, data: payload).hasPrefix("226 "))
        XCTAssertEqual(try Data(contentsOf: file), payload)

        let outside = server.local.appendingPathComponent("outside")
        let forbidden = server.local.appendingPathComponent("outside.txt")
        XCTAssertTrue(try session.command("MKD " + outside.path).hasPrefix("550 "))
        XCTAssertTrue(try session.store(forbidden.path, data: payload).hasPrefix("550 "))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: forbidden.path))
    }

    func testControlAndPassiveListenersAreLoopbackOnly() throws {
        let server = try ProFTPDTestServer()
        defer { server.stop() }
        let session = try server.login()
        defer { withExtendedLifetime(session) {} }
        let passive = try session.passivePort()
        let children = server.children
        XCTAssertFalse(children.isEmpty)
        let pids = ([server.masterPID] + children).map(String.init).joined(separator: ",")
        let sockets = try ProFTPDTestServer.output("/usr/sbin/lsof",
            ["-nP", "-a", "-p", pids, "-iTCP", "-sTCP:LISTEN", "-Fpn"])
        var owner: pid_t?
        var listeners = [pid_t: Set<String>]()
        for line in sockets.split(separator: "\n") {
            if line.first == "p" { owner = try XCTUnwrap(pid_t(line.dropFirst())) }
            if line.first == "n" {
                listeners[try XCTUnwrap(owner), default: []].insert(String(line.dropFirst()))
            }
        }
        XCTAssertEqual(listeners.removeValue(forKey: server.masterPID), ["127.0.0.1:\(server.port)"])
        XCTAssertEqual(Set(listeners.values.flatMap { $0 }), ["127.0.0.1:\(passive)"])
    }

    func testCleanupAfterMasterCrashAndThrow() throws {
        enum SimulatedFailure: Error { case failed }
        let server = try ProFTPDTestServer()
        defer { server.stop() }
        let session = try server.login()
        defer { withExtendedLifetime(session) {} }
        let children = server.children
        XCTAssertFalse(children.isEmpty)
        XCTAssertTrue(children.contains { getpgid($0) == server.masterPID })
        func failingBody() throws {
            defer { server.stop() }
            try server.crashMaster()
            XCTAssertTrue(try session.command("NOOP").hasPrefix("200 "))
            throw SimulatedFailure.failed
        }
        do { try failingBody() } catch SimulatedFailure.failed {}
        for pid in children + [server.masterPID] {
            let gone = kill(pid, 0) == -1 && errno == ESRCH
            XCTAssertTrue(gone, "Surviving PID \(pid)")
        }
        let commands = try ProFTPDTestServer.output("/bin/ps", ["-axww", "-o", "command="])
        XCTAssertFalse(commands.contains(server.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.directory.path))
    }
}
