import Foundation
import Darwin
import XCTest
import LibArchiveBridge
@testable import RangeCommander

/// Issue #195: symbolic links are archived as links, extracted only with targets that stay in the
/// extracted folder, and shown as inert rows when a ZIP is browsed. Fixtures are written here from
/// raw bytes or with the app's own writer, in disposable folders.
final class ArchiveSymlinkTests: XCTestCase {

    // MARK: - Creating

    func testCreateStoresLinksWithExactTargetsInEveryFormat() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("src", isDirectory: true)
        try makeDirectory(source.path + "/folder/sub")
        try write("file", to: source.path + "/folder/file.txt")
        try write("inner", to: source.path + "/folder/sub/inner.txt")
        let czechNFC = "P\u{159}\u{ED}loha \u{10D}.txt"
        let czechNFD = "P\u{72}\u{30C}i\u{301}loha.txt"
        let links: [(path: String, target: String)] = [
            ("folder/toFile", "file.txt"),
            ("folder/toFolder", "sub"),
            ("folder/dangling", "missing.txt"),
            ("folder/up", "../folder/sub"),
            ("folder/czechNFC", czechNFC),
            ("folder/czechNFD", czechNFD),
            ("topLink", "folder/file.txt"),
            ("topDangling", "nowhere")
        ]
        for link in links { try symlink(link.target, at: source.path + "/" + link.path) }
        let sources = ["folder", "topLink", "topDangling"].map { URL(exactPath: source.path + "/" + $0) }

        for format in ArchiveFormat.allCases {
            let archive = root.appendingPathComponent("links.\(format.fileExtension)")
            _ = try await SystemArchiveService().createArchive(sources, format: format, destination: archive)
            let output = root.appendingPathComponent("out-\(format.rawValue)", isDirectory: true)
            _ = try await SystemArchiveService().extractArchive(archive, to: output)

            for link in links {
                let extracted = try linkTarget(output.path + "/" + link.path)
                if format == .zip {
                    XCTAssertEqual(extracted, Array(link.target.utf8), "\(format): \(link.path)")
                } else {
                    // libarchive's TAR reader gives names and targets in NFD, as before #195.
                    XCTAssertEqual(String(decoding: extracted, as: UTF8.self), link.target, "\(format): \(link.path)")
                }
            }
            if format == .tar {
                // The writer stores the exact bytes of both Unicode forms.
                let bytes = try Data(contentsOf: archive)
                for target in [czechNFC, czechNFD] { XCTAssertNotNil(bytes.range(of: Data(target.utf8)), target) }
            }
            XCTAssertEqual(try String(contentsOfFile: output.path + "/folder/file.txt", encoding: .utf8), "file")
            XCTAssertEqual(try String(contentsOfFile: output.path + "/folder/sub/inner.txt", encoding: .utf8), "inner")
            // The link to a folder is stored as a link; nothing below it is archived.
            XCTAssertEqual(try fileType(output.path + "/folder/toFolder"), S_IFLNK)
            let stored = try storedEntries(archive)
            XCTAssertEqual(stored["folder/toFolder"]?.target, "sub", "\(format)")
            XCTAssertFalse(stored.keys.contains { $0.hasPrefix("folder/toFolder/") }, "\(format)")
        }
    }

    func testCreateStoresAbsoluteTargetsThatExtractionThenRefuses() async throws {
        let root = try temporaryDirectory()
        let outside = try makeOutside(in: root)
        let source = root.appendingPathComponent("src", isDirectory: true)
        try makeDirectory(source.path)
        try symlink(outside.path, at: source.path + "/abs")
        try symlink("/etc", at: source.path + "/etc")

        for format in ArchiveFormat.allCases {
            let archive = root.appendingPathComponent("absolute.\(format.fileExtension)")
            _ = try await SystemArchiveService().createArchive([URL(exactPath: source.path + "/abs"), URL(exactPath: source.path + "/etc")],
                                                               format: format, destination: archive)
            let stored = try storedEntries(archive)
            XCTAssertEqual(stored["abs"]?.target, outside.path, "\(format)")
            XCTAssertEqual(stored["etc"]?.target, "/etc", "\(format)")

            let before = try snapshot(root)
            do {
                _ = try await SystemArchiveService().extractArchive(archive, to: root.appendingPathComponent("out"))
                XCTFail("\(format): an absolute link is refused")
            } catch let error as ArchiveServiceError {
                XCTAssertEqual(error, .archiveLinkEscapesDestination("abs"), "\(format)")
            }
            XCTAssertEqual(try snapshot(root), before, "\(format)")
        }
    }

    func testCreateKeepsHardLinkedFilesAsRegularFiles() async throws {
        let root = try temporaryDirectory()
        try write("same", to: root.path + "/one.txt")
        XCTAssertEqual(link(root.path + "/one.txt", root.path + "/two.txt"), 0)
        let archive = root.appendingPathComponent("hard.tar")
        _ = try await SystemArchiveService().createArchive([root.appendingPathComponent("one.txt"), root.appendingPathComponent("two.txt")],
                                                           format: .tar, destination: archive)
        let stored = try storedEntries(archive)
        XCTAssertEqual(stored["one.txt"]?.type, Int32(RC_TAR_ENTRY_REGULAR))
        XCTAssertEqual(stored["two.txt"]?.type, Int32(RC_TAR_ENTRY_REGULAR))
    }

    func testCreateArchivesADanglingLinkSelectedOnItsOwn() async throws {
        let root = try temporaryDirectory()
        let link = root.path + "/dangling"
        try symlink("missing-\(UUID().uuidString)", at: link)
        let archive = root.appendingPathComponent("dangling.zip")

        _ = try await SystemArchiveService().createArchive([URL(exactPath: link)], format: .zip, destination: archive)

        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: output)
        XCTAssertEqual(try linkTarget(output.path + "/dangling"), try linkTarget(link))
    }

    // MARK: - Browsing

    @MainActor
    func testZIPWithALinkIsBrowsableAndTheLinkIsAnInertRow() async throws {
        let root = try temporaryDirectory()
        let archive = try writeZIP([.directory("docs/"), .file("docs/a.txt", "A"), .symlink("link", "docs/a.txt"),
                                    .symlink("outside", "../../outside")], in: root)

        let index = try ArchiveIndex.open(archive)
        let items = try index.items(in: "")
        XCTAssertEqual(Set(items.map(\.name)), ["docs", "link", "outside"])
        for name in ["link", "outside"] {
            let row = try XCTUnwrap(items.first { $0.name == name })
            XCTAssertEqual(row.kind, .link)
            XCTAssertFalse(row.isDirectory)
            // F3 and Enter use this loader: it never shows the target's content.
            let directory = try temporaryDirectory()
            let result = try ArchiveIndex.extractMemberForViewer(archiveURL: archive, memberPath: name, into: directory)
            guard case .regularOnly = result else { return XCTFail("\(name): \(result)") }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }

        let browser = ArchiveBrowserModel(archiveURL: archive)
        defer { browser.dismiss() }
        for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        let link = try XCTUnwrap(browser.items.first { $0.name == "link" })
        browser.open(link)
        XCTAssertTrue(browser.items.map(\.name).contains("link"), "A link row is not entered")
        XCTAssertThrowsError(try browser.extractionMembers(for: [link])) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .unsupportedEntry("link"))
        }
    }

    func testZIPLinkWithAnEntryBelowItAndZIPSpecialEntriesAreRefused() throws {
        let root = try temporaryDirectory()
        let orders: [([Member], String)] = [
            ([.directory("docs/"), .symlink("link", "docs"), .file("link/x.txt", "x")], "link/x.txt"),
            ([.directory("docs/"), .file("link/x.txt", "x"), .symlink("link", "docs")], "link")
        ]
        for (members, refused) in orders {
            XCTAssertThrowsError(try ArchiveIndex.open(try writeZIP(members, in: root))) { error in
                XCTAssertEqual(error as? ArchiveBrowserError, .duplicateEntry(refused))
            }
        }
        XCTAssertThrowsError(try ArchiveIndex.open(try writeZIP([.device("device")], in: root))) { error in
            XCTAssertEqual(error as? ArchiveBrowserError, .unsupportedEntry("device"))
        }
    }

    /// A link target compressed with deflate, as many ZIP tools store it.
    private func makeDeflatedLinkZIP(in root: URL) throws -> URL {
        try writeZIP([.directory("d/"), .file("d/a.txt", "payload payload payload"), .symlink("l", "d/a.txt"),
                      .file("z.txt", "after the link")], in: root, deflate: true)
    }

    func testDeflatedZIPLinkIsAnInertRow() throws {
        let root = try temporaryDirectory()
        let archive = try makeDeflatedLinkZIP(in: root)
        let items = try ArchiveIndex.open(archive).items(in: "")
        XCTAssertEqual(items.first { $0.name == "l" }?.kind, .link)
        XCTAssertEqual(items.first { $0.name == "z.txt" }?.size, 14)
        let directory = try temporaryDirectory()
        guard case .regularOnly = try ArchiveIndex.extractMemberForViewer(archiveURL: archive, memberPath: "l", into: directory) else {
            return XCTFail("A link never shows content")
        }
        XCTAssertEqual(try storedEntries(archive)["l"]?.target, "d/a.txt")
    }

    func testDeflatedZIPLinkExtractsWithItsExactTarget() async throws {
        let root = try temporaryDirectory()
        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(try makeDeflatedLinkZIP(in: root), to: output)
        XCTAssertEqual(try linkTarget(output.path + "/l"), Array("d/a.txt".utf8))
        XCTAssertEqual(try String(contentsOfFile: output.path + "/l", encoding: .utf8), "payload payload payload")
        XCTAssertEqual(try String(contentsOfFile: output.path + "/z.txt", encoding: .utf8), "after the link")
    }

    /// TAR.GZ is compressed as a whole; its links were never affected.
    func testTARGZLinkIsUnaffectedByTheDeflatedZIPFix() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("src", isDirectory: true)
        try makeDirectory(source.path + "/d")
        try write("payload", to: source.path + "/d/a.txt")
        try symlink("d/a.txt", at: source.path + "/l")
        let archive = root.appendingPathComponent("links.tar.gz")
        _ = try await SystemArchiveService().createArchive([URL(exactPath: source.path + "/d"), URL(exactPath: source.path + "/l")],
                                                           format: .tarGz, destination: archive)
        XCTAssertEqual(try ArchiveIndex.open(archive).items(in: "").first { $0.name == "l" }?.kind, .link)
        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: output)
        XCTAssertEqual(try linkTarget(output.path + "/l"), Array("d/a.txt".utf8))
    }

    // MARK: - Extracting

    func testSafeRelativeLinksExtractWithExactTargets() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let links: [(path: String, target: String)] = [
                ("lf", "a/file.txt"), ("ld", "a"), ("dangling", "missing"), ("a/l", "../b"),
                ("a/chain", "../ld/file.txt"), ("b/self", ".")
            ]
            let archive = try writeFixture(format, [.directory("a/"), .file("a/file.txt", "A"), .directory("b/"),
                                                    .file("b/x.txt", "X")] + links.map { .symlink($0.path, $0.target) },
                                           in: root)
            let output = root.appendingPathComponent("out", isDirectory: true)
            _ = try await SystemArchiveService().extractArchive(archive, to: output)

            for link in links {
                XCTAssertEqual(try linkTarget(output.path + "/" + link.path), Array(link.target.utf8), "\(format): \(link.path)")
            }
            XCTAssertEqual(try String(contentsOfFile: output.path + "/a/file.txt", encoding: .utf8), "A")
            XCTAssertEqual(try String(contentsOfFile: output.path + "/a/chain", encoding: .utf8), "A")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).filter { $0.hasPrefix(".range-commander") }, [])
        }
    }

    func testLinksThatWouldBeWrittenThroughOrDuplicatedAreRefused() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let cases: [([Member], ArchiveServiceError)] = [
                ([.directory("sub/"), .symlink("dir", "sub"), .file("dir/evil.txt", "x")], .archiveEntryEscapesDestination("dir/evil.txt")),
                ([.directory("sub/"), .symlink("dir", "sub"), .directory("dir/inner/")], .archiveEntryEscapesDestination("dir/inner/")),
                ([.file("dir/evil.txt", "x"), .symlink("dir", "sub")], .destinationCollision("dir")),
                ([.symlink("l", "a"), .symlink("l", "b")], .destinationCollision("l")),
                ([.symlink("l", "a"), .file("l", "x")], .destinationCollision("l"))
            ]
            for (members, expected) in cases {
                try await assertRefused(format, members, expected)
            }
            // The outside folder's absolute path is only known here.
            let root = try temporaryDirectory()
            let outside = try makeOutside(in: root)
            try await assertRefused(format, [.symlink("dir", outside.path), .file("dir/evil.txt", "x")],
                                    ArchiveServiceError.archiveLinkEscapesDestination("dir"), in: root)
        }
    }

    func testCaseVariantOfALinkIsNeverWrittenThrough() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true
            let members: [Member] = [.directory("sub/"), .symlink("l", "sub"), .file("L/evil.txt", "x")]
            if caseSensitive {
                let output = root.appendingPathComponent("out")
                _ = try await SystemArchiveService().extractArchive(try writeFixture(format, members, in: root), to: output)
                XCTAssertEqual(try fileType(output.path + "/L"), S_IFDIR)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path + "/sub"), [])
            } else {
                try await assertRefused(format, members, ArchiveServiceError.destinationCollision("l"), in: root)
            }
        }
    }

    func testAbsoluteLinksAreRefusedAndNothingIsWrittenOutside() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let child = "range-commander-\(UUID().uuidString)"
            try await assertRefused(format, [.symlink("etc", "/etc"), .file("etc/\(child)", "x")], ArchiveServiceError.archiveLinkEscapesDestination("etc"))
            XCTAssertFalse(SystemArchiveService.itemExists(URL(fileURLWithPath: "/etc/\(child)")))

            let root = try temporaryDirectory()
            let outside = try makeOutside(in: root)
            try await assertRefused(format, [.file("a.txt", "a"), .symlink("abs", outside.path + "/sentinel.txt")],
                                    ArchiveServiceError.archiveLinkEscapesDestination("abs"), in: root)
        }
    }

    func testLinksThatLeaveTheFolderAreRefused() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let cases: [([Member], String)] = [
                // Escaping with "..", at the top and nested.
                ([.symlink("up", "../outside"), .file("z.txt", "z")], "up"),
                ([.directory("a/"), .symlink("a/up", "../../outside")], "a/up"),
                // Escaping only after normalization.
                ([.directory("a/"), .symlink("l", "a/../../outside")], "l"),
                ([.directory("a/b/"), .symlink("a/b/l", "..//./../../outside")], "a/b/l"),
                ([.symlink("l", "./x/.././/../outside")], "l"),
                ([.file("f.txt", "f"), .symlink("l", "f.txt/../../outside")], "l"),
                // Escaping through other links of the archive.
                ([.directory("d/"), .symlink("d/l1", ".."), .symlink("l2", "d/l1/../outside")], "l2"),
                ([.directory("d/"), .symlink("d/l1", ".."), .symlink("l2", "D/l1/..")], "l2"),
                ([.directory("d/"), .symlink("d/up", ".."), .symlink("x", "d/up"), .symlink("y", "x/..")], "y"),
                ([.symlink("y", "x/.."), .directory("d/"), .symlink("d/up", ".."), .symlink("x", "d/up")], "y"),
                ([.directory("\u{E9}/"), .symlink("\u{E9}/l", ".."), .symlink("m", "e\u{301}/l/..")], "m"),
                // Loops cannot be resolved.
                ([.symlink("a", "b"), .symlink("b", "a")], "a"),
                ([.symlink("self", "self/x")], "self")
            ]
            for (members, entry) in cases {
                try await assertRefused(format, members, ArchiveServiceError.archiveLinkEscapesDestination(entry))
            }
        }
    }

    func testAPreExistingLinkInTheDestinationIsACollisionAndIsNotFollowed() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let outside = try makeOutside(in: root)
            let destination = root.appendingPathComponent("out", isDirectory: true)
            try makeDirectory(destination.path)
            let missing = root.path + "/missing-\(UUID().uuidString)"
            try symlink(missing, at: destination.path + "/l")
            try symlink(outside.path, at: destination.path + "/x")
            let cases: [([Member], String)] = [
                ([.file("l", "x")], "l"),
                ([.symlink("l", "a")], "l"),
                ([.directory("x/"), .file("x/evil.txt", "x")], "x")
            ]
            for (members, name) in cases {
                try await assertRefused(format, members, ArchiveServiceError.destinationCollision(name), in: root, destination: destination)
            }
            XCTAssertFalse(SystemArchiveService.itemExists(URL(fileURLWithPath: missing)))
        }
    }

    /// Archive folders are new, so only the destination folder itself holds earlier content. A link
    /// may not lead out through a link that is already there, also through the archive's other links.
    func testLinksThatLeaveThroughALinkAlreadyInTheDestinationAreRefused() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let outside = try makeOutside(in: root)
            let destination = root.appendingPathComponent("out", isDirectory: true)
            try makeDirectory(destination.path + "/real")
            try symlink(outside.path, at: destination.path + "/ext")
            try symlink(outside.path, at: destination.path + "/real/y")
            let cases: [([Member], String)] = [
                ([.symlink("l", "ext/sentinel.txt")], "l"),
                ([.directory("a/"), .symlink("a/l", "../ext")], "a/l"),
                ([.symlink("l", "ext")], "l"),
                ([.symlink("other", "real"), .symlink("x", "other/y")], "x"),
                ([.symlink("x", "real/y/z")], "x"),
                ([.directory("a/"), .symlink("a/up", ".."), .symlink("x", "a/up/ext/sentinel.txt")], "x")
            ]
            for (members, entry) in cases {
                try await assertRefused(format, members, ArchiveServiceError.archiveLinkEscapesDestination(entry),
                                        in: root, destination: destination)
            }
            // Another spelling of an extracted item is not checked in the destination; it is refused.
            let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true
            if !caseSensitive {
                try await assertRefused(format, [.symlink("up", "."), .symlink("x", "UP/ext")],
                                        ArchiveServiceError.archiveLinkEscapesDestination("x"), in: root, destination: destination)
            }
        }
    }

    /// #213: into a destination opened through a link, only that folder is resolved. The archive's
    /// links keep their exact targets, and a link already inside the real folder is still a
    /// collision and is never followed.
    func testExtractionIntoAFolderOpenedThroughALinkKeepsTheLinkRules() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let outside = try makeOutside(in: root)
            let destination = root.appendingPathComponent("dest", isDirectory: true)
            try makeDirectory(destination.path)
            try symlink(outside.path, at: destination.path + "/ext")
            let alias = root.appendingPathComponent("alias", isDirectory: true)
            try symlink(destination.path, at: alias.path)

            let archive = try writeFixture(format, [.directory("a/"), .file("a/file.txt", "A"), .symlink("lf", "a/file.txt")],
                                           in: root)
            _ = try await SystemArchiveService().extractArchive(archive, to: alias)
            XCTAssertEqual(try String(contentsOfFile: destination.path + "/a/file.txt", encoding: .utf8), "A", "\(format)")
            XCTAssertEqual(try linkTarget(destination.path + "/lf"), Array("a/file.txt".utf8), "\(format)")
            XCTAssertEqual(try fileType(alias.path), S_IFLNK, "\(format)")
            XCTAssertEqual(try linkTarget(alias.path), Array(destination.path.utf8), "\(format)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), ["a", "ext", "lf"])

            try await assertRefused(format, [.symlink("l", "ext/sentinel.txt")],
                                    ArchiveServiceError.archiveLinkEscapesDestination("l"), in: root, destination: alias)
            try await assertRefused(format, [.directory("ext/"), .file("ext/evil.txt", "x")],
                                    ArchiveServiceError.destinationCollision("ext"), in: root, destination: alias)
        }
    }

    func testLinksIntoExistingPlainFoldersOrMissingNamesAreExtracted() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let destination = root.appendingPathComponent("out", isDirectory: true)
            try makeDirectory(destination.path + "/ext/sub")
            try write("existing", to: destination.path + "/ext/file.txt")
            let links: [(String, String)] = [("l", "ext/sub"), ("m", "ext/file.txt/x"), ("n", "missing/x"), ("o", "ext"),
                                             ("other", "ext"), ("p", "other/sub")]
            _ = try await SystemArchiveService().extractArchive(try writeFixture(format, links.map { .symlink($0.0, $0.1) }, in: root),
                                                                to: destination)
            for (path, target) in links {
                XCTAssertEqual(try linkTarget(destination.path + "/" + path), Array(target.utf8), "\(format): \(path)")
            }
        }
    }

    func testCancellationDuringCommitRollsBackDanglingLinks() async throws {
        for (members, cancelAfter) in [([Member.file("a.txt", "a"), .symlink("z-dangling", "missing")], "z-dangling"),
                                       ([.symlink("a-dangling", "missing"), .file("b.txt", "b")], "a-dangling")] {
            let root = try temporaryDirectory()
            let archive = try writeZIP(members, in: root)
            let destination = root.appendingPathComponent("out", isDirectory: true)
            try makeDirectory(destination.path)
            let task = TaskBox()
            let service = SystemArchiveService(moveItem: { source, target in
                try FileManager.default.moveItem(at: source, to: target)
                if source.lastPathComponent == cancelAfter { task.cancel() }
            })
            let before = try snapshot(root)
            let extraction = Task { try await service.extractArchive(archive, to: destination) }
            task.set(extraction)
            do {
                _ = try await extraction.value
                XCTFail("Expected cancellation during commit")
            } catch let error as ArchiveServiceError {
                XCTAssertEqual(error, .cancelled)
            }
            XCTAssertEqual(try snapshot(root), before, cancelAfter)
        }
    }

    func testHardLinksAndSpecialEntriesKeepTheirMessages() async throws {
        try await assertRefused(.tar, [.file("a.txt", "a"), .hardlink("h", "a.txt")], ArchiveServiceError.archiveContainsLink("h"))
        for format in [FixtureFormat.zip, .tar] {
            try await assertRefused(format, [.file("a.txt", "a"), .device("device")], ArchiveBrowserError.unsupportedEntry("device"))
        }
        XCTAssertEqual(ArchiveServiceError.archiveContainsLink("h").message(locale: Locale(identifier: "en")),
                       "The archive contains an unsupported symbolic or hard link: h.")
        XCTAssertEqual(ArchiveServiceError.archiveLinkEscapesDestination("l").message(locale: Locale(identifier: "en")),
                       "The archive contains a symbolic link that points outside the extracted folder: l.")
        XCTAssertEqual(ArchiveServiceError.archiveLinkEscapesDestination("l").message(locale: Locale(identifier: "cs")),
                       "Archiv obsahuje symbolick\u{FD} odkaz, kter\u{FD} m\u{ED}\u{159}\u{ED} mimo rozbalovanou slo\u{17E}ku: l.")
    }

    /// Files and folders keep their quarantine; links get none and no step follows them.
    func testQuarantineMarksFilesAndFoldersButNotLinks() async throws {
        let root = try temporaryDirectory()
        let archive = try writeZIP([.directory("a/"), .file("a/file.txt", "A"), .symlink("l", "a/file.txt"),
                                    .symlink("a/up", ".."), .symlink("dangling", "missing")], in: root)
        let name = "com.apple.quarantine"
        XCTAssertEqual(testQuarantineValue.withUnsafeBytes { setxattr(archive.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }, 0)
        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(archive, to: output)

        for path in ["a", "a/file.txt"] {
            XCTAssertGreaterThan(getxattr(output.path + "/" + path, name, nil, 0, 0, XATTR_NOFOLLOW), 0, path)
        }
        for path in ["l", "a/up", "dangling"] {
            XCTAssertEqual(try fileType(output.path + "/" + path), S_IFLNK, path)
            XCTAssertEqual(getxattr(output.path + "/" + path, name, nil, 0, 0, XATTR_NOFOLLOW), -1, path)
            XCTAssertEqual(errno, ENOATTR, path)
        }
    }

    /// Only links this extraction created, with their checked targets, may be in the staging folder.
    func testForeignOrChangedLinksInTheStagingFolderAreRefused() async throws {
        let plants: [(String, String)] = [("planted", "../../outside"), ("l", "../outside")]
        for (name, target) in plants {
            let root = try temporaryDirectory()
            _ = try makeOutside(in: root)
            let archive = try writeZIP([.directory("a/"), .symlink("l", "a")], in: root)
            let destination = root.appendingPathComponent("out", isDirectory: true)
            try makeDirectory(destination.path)
            let before = try snapshot(root)
            let service = SystemArchiveService()
            let plant: ArchiveProgressHandler = { progress in
                guard progress.totalItems != nil, progress.completedItems == 0,
                      let staging = try? FileManager.default.contentsOfDirectory(atPath: destination.path)
                        .first(where: { $0.hasPrefix(".range-commander-extract-") }) else { return }
                let path = destination.path + "/" + staging + "/" + name
                _ = unlink(path)
                _ = Darwin.symlink(target, path)
            }
            do {
                _ = try await service.extractArchive(archive, to: destination, progress: plant)
                XCTFail("\(name): a link that this extraction did not create is refused")
            } catch let error as ArchiveServiceError {
                XCTAssertEqual(error, .unexpectedStagingPath, name)
            }
            XCTAssertEqual(try snapshot(root), before, name)
        }
    }

    /// Like names (#194): a ZIP target that is not UTF-8 is decoded as CP852, a TAR one is refused.
    func testNonUTF8LinkTargets() async throws {
        let target = "\u{DA}\u{10D}ty.txt" // "Účty.txt"
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatin2.rawValue)))
        let bytes = Array(try XCTUnwrap(target.data(using: encoding)))
        XCTAssertNil(String(bytes: bytes, encoding: .utf8))

        let root = try temporaryDirectory()
        let output = root.appendingPathComponent("out", isDirectory: true)
        _ = try await SystemArchiveService().extractArchive(try writeZIP([.rawSymlink("legacy", bytes)], in: root), to: output)
        XCTAssertEqual(try linkTarget(output.path + "/legacy"), Array(target.utf8))

        try await assertRefused(.tar, [.file("a.txt", "a"), .rawSymlink("legacy", bytes)], ArchiveServiceError.archiveContainsLink("legacy"))
    }

    // MARK: - Separator bytes (#271)

    /// A slash followed by a combining mark is one Swift Character, but `openat` and `mkdirat` split a
    /// path at the slash byte. Such names are refused, and nothing appears next to the staging folder:
    /// not in the destination (which already exists here, so a stray item would stay) nor above it.
    func testHiddenSeparatorsInEntryNamesAreRefusedAndNothingIsWrittenOutside() async throws {
        let cases: [(Member, String)] = [
            (.file("../\u{301}x", "x"), "../\u{301}x"),
            (.file("../\u{301}d/f.txt", "x"), "../\u{301}d/f.txt"),
            (.directory("../\u{301}d/"), "../\u{301}d"),
            (.symlink("../\u{301}l", "a.txt"), "../\u{301}l"),
            (.file("a/../\u{301}x", "x"), "a/../\u{301}x"),
            // Absolute for `openat`; "/" is not writable, so nothing can appear there either.
            (.file("/\u{301}range-commander-271", "x"), "/\u{301}range-commander-271")
        ]
        for format in [FixtureFormat.zip, .tar] {
            for (member, refused) in cases {
                let (root, destination) = try existingDestination()
                try await assertRefused(format, [.file("a.txt", "a"), member], ArchiveServiceError.archiveEntryEscapesDestination(refused),
                                        in: root, destination: destination)
            }
        }
    }

    /// A later error must not leave behind an item that a hidden separator put outside staging.
    func testAnErrorAfterAHiddenSeparatorLeavesNothingOutside() async throws {
        for format in [FixtureFormat.zip, .tar] {
            let (root, destination) = try existingDestination()
            try await assertRefused(format, [.file("../\u{301}x", "x"), .device("device")],
                                    ArchiveServiceError.archiveEntryEscapesDestination("../\u{301}x"), in: root, destination: destination)
        }
    }

    /// Cancelled at its first data, an extraction leaves nothing outside staging either.
    func testCancellationWithAHiddenSeparatorLeavesNothingOutside() async throws {
        let orders: [[Member]] = [[.file("../\u{301}x", "payload"), .file("b.txt", "b")],
                                  [.file("a.txt", "payload"), .file("../\u{301}x", "x")]]
        for format in [FixtureFormat.zip, .tar] {
            for members in orders {
                let (root, destination) = try existingDestination()
                let archive = try writeFixture(format, members, in: root)
                let before = try snapshot(root)
                let task = TaskBox()
                let cancelOnData: ArchiveProgressHandler = { if $0.completedBytes != nil { task.cancel() } }
                let extraction = Task { try await SystemArchiveService().extractArchive(archive, to: destination, progress: cancelOnData) }
                task.set(extraction)
                do {
                    _ = try await extraction.value
                    XCTFail("\(format): \(members) must be refused or cancelled")
                } catch let error as ArchiveServiceError {
                    // The hidden separator is refused before any data is read, or the first data cancels.
                    XCTAssertTrue(error == .cancelled || error == .archiveEntryEscapesDestination("../\u{301}x"), "\(format): \(error)")
                    if case .file("a.txt", _) = members[0] { XCTAssertEqual(error, .cancelled, "\(format)") }
                }
                XCTAssertEqual(try snapshot(root), before, "\(format): \(members)")
            }
        }
    }

    func testLinkTargetsWithAHiddenLeadingSeparatorAreRefused() async throws {
        for format in [FixtureFormat.zip, .tar] {
            for target in ["/\u{301}etc", "\\\u{301}etc"] {
                let (root, destination) = try existingDestination()
                try await assertRefused(format, [.file("a.txt", "a"), .symlink("l", target)],
                                        ArchiveServiceError.archiveLinkEscapesDestination("l"), in: root, destination: destination)
            }
        }
    }

    /// The selection is staged in the temporary folder, which is a test folder here.
    func testSelectedEntryWithAHiddenSeparatorIsRefusedAndNothingIsWrittenOutsideTheStage() throws {
        for format in [FixtureFormat.zip, .tar] {
            let (root, destination) = try existingDestination()
            let temporary = root.appendingPathComponent("tmp", isDirectory: true)
            try makeDirectory(temporary.path)
            let archive = try writeFixture(format, [.file("a.txt", "a"), .file("../\u{301}x", "x")], in: root)
            let before = try snapshot(root)
            let service = SystemArchiveService(fileManager: TemporaryFolderFileManager(temporary))
            XCTAssertThrowsError(try service.stageSelectedEntries(archive: archive, paths: ["../\u{301}x"],
                                                                  expectedIdentity: try ArchiveIndex.identity(of: archive))) { error in
                XCTAssertEqual(error as? ArchiveServiceError, .archiveEntryEscapesDestination("../\u{301}x"), "\(format)")
            }
            XCTAssertThrowsError(try ArchiveSelectionExtractionPlan(archive: archive, paths: ["../\u{301}x"], destination: destination)) { error in
                XCTAssertEqual(error as? ArchiveServiceError, .archiveEntryEscapesDestination("../\u{301}x"), "\(format)")
            }
            XCTAssertEqual(try snapshot(root), before, "\(format)")
        }
    }

    /// A name may start with a combining mark, after a real separator or at the top. It keeps its
    /// exact bytes, in the whole archive, with and without quarantine, and in a selection.
    @MainActor
    func testNamesThatStartWithACombiningMarkKeepTheirBytes() async throws {
        let name = "\u{301}name", top = "\u{301}top"
        for format in [FixtureFormat.zip, .tar] {
            let root = try temporaryDirectory()
            let archive = try writeFixture(format, [.directory("dir/"), .file("dir/" + name, "content"), .file(top, "top")], in: root)
            for quarantined in [false, true] {
                let label = "\(format), quarantined: \(quarantined)"
                if quarantined {
                    XCTAssertEqual(testQuarantineValue.withUnsafeBytes {
                        setxattr(archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
                    }, 0)
                }
                let output = root.appendingPathComponent("out-\(quarantined)", isDirectory: true)
                _ = try await SystemArchiveService().extractArchive(archive, to: output)
                XCTAssertEqual(try rawNames(output.path), [Array("dir".utf8), Array(top.utf8)].sorted { $0.lexicographicallyPrecedes($1) }, label)
                XCTAssertEqual(try rawNames(output.path + "/dir"), [Array(name.utf8)], label)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: output.path + "/dir/" + name)), Data("content".utf8), label)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: output.path + "/" + top)), Data("top".utf8), label)
            }

            let selected = root.appendingPathComponent("selected", isDirectory: true)
            try makeDirectory(selected.path)
            let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: ["dir/" + name], destination: selected)
            XCTAssertEqual(plan.topLevelNames, ["dir"], "\(format)")
            try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTAssertEqual(try rawNames(selected.path), [Array("dir".utf8)], "\(format)")
            XCTAssertEqual(try rawNames(selected.path + "/dir"), [Array(name.utf8)], "\(format)")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: selected.path + "/dir/" + name)), Data("content".utf8), "\(format)")
        }
    }

    /// A test folder with an existing destination "out" that holds a sentinel file.
    private func existingDestination() throws -> (root: URL, destination: URL) {
        let root = try temporaryDirectory()
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try makeDirectory(destination.path)
        try write("sentinel", to: destination.path + "/sentinel.txt")
        return (root, destination)
    }

    /// The names in a folder as the volume stores them, sorted by bytes.
    private func rawNames(_ path: String) throws -> [[UInt8]] {
        guard let handle = opendir(path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(handle) }
        var names: [[UInt8]] = []
        while let entry = readdir(handle) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
            if name != [46], name != [46, 46] { names.append(name) }
        }
        return names.sorted { $0.lexicographicallyPrecedes($1) }
    }

    private final class TemporaryFolderFileManager: FileManager, @unchecked Sendable {
        private let folder: URL
        init(_ folder: URL) { self.folder = folder; super.init() }
        override var temporaryDirectory: URL { folder }
    }

    // MARK: - Helpers

    /// Extracts into `destination` (default: a new folder that the extraction creates) and checks that
    /// it fails with `expected` and leaves everything in the test's folder as it was.
    private func assertRefused<E: Error & Equatable>(_ format: FixtureFormat, _ members: [Member], _ expected: E, in root: URL? = nil,
                                                     destination: URL? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        let root = try root ?? temporaryDirectory()
        if !SystemArchiveService.itemExists(root.appendingPathComponent("outside")) { _ = try makeOutside(in: root) }
        let archive = try writeFixture(format, members, in: root)
        let destination = destination ?? root.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
        let before = try snapshot(root)
        do {
            _ = try await SystemArchiveService().extractArchive(archive, to: destination)
            XCTFail("\(format): \(members) must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, "\(format): \(members)", file: file, line: line)
        }
        XCTAssertEqual(try snapshot(root), before, "\(format): \(members)", file: file, line: line)
    }

    /// A folder next to the destination with a file that no extraction may change.
    private func makeOutside(in root: URL) throws -> URL {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try makeDirectory(outside.path)
        try write("sentinel", to: outside.path + "/sentinel.txt")
        return outside
    }

    /// Every item below `root`, with file contents and link targets; links are never followed.
    private func snapshot(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        func walk(_ path: String, _ relative: String) throws {
            guard let handle = opendir(path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { closedir(handle) }
            while let entry = readdir(handle) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                    String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                guard name != ".", name != ".." else { continue }
                let child = path + "/" + name, key = relative + "/" + name
                switch try fileType(child) {
                case S_IFDIR: result[key] = "folder"; try walk(child, key)
                case S_IFLNK: result[key] = "link " + String(decoding: try linkTarget(child), as: UTF8.self)
                case S_IFREG: result[key] = "file " + (try Data(contentsOf: URL(fileURLWithPath: child))).base64EncodedString()
                default: result[key] = "other"
                }
            }
        }
        try walk(root.path, "")
        return result
    }

    /// Entries as the bridge reads them, with link targets.
    private func storedEntries(_ archive: URL) throws -> [String: (type: Int32, target: String?)] {
        let fd = open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let token = try XCTUnwrap(rc_cancel_token_create())
        defer { rc_cancel_token_destroy(token) }
        let reader = try XCTUnwrap(rc_archive_reader_open_fd(fd, token))
        defer { rc_archive_reader_close(reader) }
        var result: [String: (type: Int32, target: String?)] = [:]
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var path: UnsafePointer<CChar>?
            var type: Int32 = 0
            var size: Int64 = 0
            let status = rc_archive_reader_next_header(reader, &path, &type, &size, UInt64.max)
            if status == 0 { break }
            XCTAssertEqual(status, 1, String(cString: rc_archive_reader_error(reader)))
            guard status == 1, let path else { break }
            var target: UnsafePointer<CChar>?
            let isSymlink = rc_archive_reader_current_symlink(reader, &target) == 1
            let name = String(cString: path)
            result[name.hasSuffix("/") ? String(name.dropLast()) : name] = (type, isSymlink ? target.map { String(cString: $0) } : nil)
            while rc_archive_reader_read_data(reader, &buffer, buffer.count, UInt64.max) > 0 {}
        }
        return result
    }

    enum FixtureFormat: CustomStringConvertible {
        case zip, tar
        var description: String { self == .zip ? "zip" : "tar" }
    }

    enum Member {
        case file(String, String)
        case directory(String)
        case symlink(String, String)
        case hardlink(String, String)
        case fifo(String)
        /// A character device.
        case device(String)
        /// A link whose target is given as raw bytes.
        case rawSymlink(String, [UInt8])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderLinks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// Created with the exact bytes; Foundation could change the Unicode form of the target.
    private func symlink(_ target: String, at path: String) throws {
        guard Darwin.symlink(target, path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func linkTarget(_ path: String) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = buffer.withUnsafeMutableBufferPointer { raw in
            raw.baseAddress!.withMemoryRebound(to: CChar.self, capacity: raw.count) { readlink(path, $0, raw.count) }
        }
        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Array(buffer.prefix(count))
    }

    private func fileType(_ path: String) throws -> mode_t {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mode & S_IFMT
    }

    private func writeFixture(_ format: FixtureFormat, _ members: [Member], in root: URL) throws -> URL {
        format == .zip ? try writeZIP(members, in: root) : try writeTAR(members, in: root)
    }

    /// A stored ZIP made by "Unix", so that libarchive reads the type from the external attributes.
    /// With `deflate`, every non-empty body, a link's target too, is compressed (method 8).
    private func writeZIP(_ members: [Member], in root: URL, deflate: Bool = false) throws -> URL {
        var output = Data(), central = Data()
        func le16(_ value: Int, _ data: inout Data) { data.append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]) }
        func le32(_ value: UInt32, _ data: inout Data) {
            data.append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8(value >> 24)])
        }
        for member in members {
            let name: String, body: Data, mode: UInt32
            switch member {
            case .file(let path, let text): (name, body, mode) = (path, Data(text.utf8), UInt32(S_IFREG) | 0o644)
            case .directory(let path): (name, body, mode) = (path, Data(), UInt32(S_IFDIR) | 0o755)
            case .symlink(let path, let target): (name, body, mode) = (path, Data(target.utf8), UInt32(S_IFLNK) | 0o755)
            case .device(let path): (name, body, mode) = (path, Data(), UInt32(S_IFCHR) | 0o644)
            case .rawSymlink(let path, let target): (name, body, mode) = (path, Data(target), UInt32(S_IFLNK) | 0o755)
            case .hardlink, .fifo: throw XCTSkip("libarchive reads a ZIP FIFO as a file, and ZIP has no hard links")
            }
            let nameBytes = Data(name.utf8)
            let offset = UInt32(output.count)
            let crc = Self.crc32(body)
            let flags = nameBytes.contains(where: { $0 >= 0x80 }) ? 0x0800 : 0
            let method = deflate && !body.isEmpty ? 8 : 0
            // Apple's "zlib" is raw DEFLATE, as ZIP stores it.
            let stored = method == 8 ? try (body as NSData).compressed(using: .zlib) as Data : body
            le32(0x04034b50, &output); le16(20, &output); le16(flags, &output); le16(method, &output)
            le16(0, &output); le16(0x21, &output); le32(crc, &output)
            le32(UInt32(stored.count), &output); le32(UInt32(body.count), &output)
            le16(nameBytes.count, &output); le16(0, &output); output.append(nameBytes); output.append(stored)
            le32(0x02014b50, &central); le16(0x0314, &central); le16(20, &central); le16(flags, &central); le16(method, &central)
            le16(0, &central); le16(0x21, &central); le32(crc, &central)
            le32(UInt32(stored.count), &central); le32(UInt32(body.count), &central)
            le16(nameBytes.count, &central); le16(0, &central); le16(0, &central); le16(0, &central); le16(0, &central)
            le32(mode << 16, &central); le32(offset, &central); central.append(nameBytes)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        le32(0x06054b50, &output); le16(0, &output); le16(0, &output)
        le16(members.count, &output); le16(members.count, &output)
        le32(UInt32(central.count), &output); le32(centralOffset, &output); le16(0, &output)
        let url = root.appendingPathComponent("fixture-\(UUID().uuidString).zip")
        try output.write(to: url)
        return url
    }

    /// A ustar archive. A link target longer than 100 bytes goes into a pax header first.
    private func writeTAR(_ members: [Member], in root: URL) throws -> URL {
        var output = Data()
        func append(name: String, type: UInt8, link: String, body: Data, mode: Int, rawLink: [UInt8]? = nil) {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ bytes: [UInt8], at offset: Int, limit: Int) {
                precondition(bytes.count <= limit, "Fixture field is too long")
                for (index, byte) in bytes.enumerated() { header[offset + index] = byte }
            }
            func octal(_ value: Int, at offset: Int, count: Int) {
                put(Array(String(format: "%0*o", count - 1, value).utf8), at: offset, limit: count - 1)
            }
            put(Array(name.utf8), at: 0, limit: 100)
            octal(mode, at: 100, count: 8); octal(0, at: 108, count: 8); octal(0, at: 116, count: 8)
            octal(body.count, at: 124, count: 12); octal(1_700_000_000, at: 136, count: 12)
            for index in 148..<156 { header[index] = 32 }
            header[156] = type
            put(rawLink ?? Array(link.utf8.prefix(100)), at: 157, limit: 100)
            put(Array("ustar\0".utf8), at: 257, limit: 6); put(Array("00".utf8), at: 263, limit: 2)
            let checksum = header.reduce(0) { $0 + Int($1) }
            put(Array(String(format: "%06o", checksum).utf8), at: 148, limit: 6)
            header[154] = 0; header[155] = 32
            output.append(contentsOf: header)
            output.append(body)
            if body.count % 512 != 0 { output.append(Data(repeating: 0, count: 512 - body.count % 512)) }
        }
        for member in members {
            let name: String, type: UInt8, link: String, body: Data, mode: Int
            switch member {
            case .file(let path, let text): (name, type, link, body, mode) = (path, 0x30, "", Data(text.utf8), 0o644)
            case .directory(let path): (name, type, link, body, mode) = (path, 0x35, "", Data(), 0o755)
            case .symlink(let path, let target): (name, type, link, body, mode) = (path, 0x32, target, Data(), 0o755)
            case .hardlink(let path, let target): (name, type, link, body, mode) = (path, 0x31, target, Data(), 0o644)
            case .fifo(let path): (name, type, link, body, mode) = (path, 0x36, "", Data(), 0o644)
            case .device(let path): (name, type, link, body, mode) = (path, 0x33, "", Data(), 0o644)
            case .rawSymlink(let path, let target):
                append(name: path, type: 0x32, link: "", body: Data(), mode: 0o755, rawLink: target)
                continue
            }
            if link.utf8.count > 100 {
                let value = "linkpath=" + link + "\n"
                var length = value.utf8.count + 2
                while String(length).utf8.count + 1 + value.utf8.count != length { length = String(length).utf8.count + 1 + value.utf8.count }
                append(name: "PaxHeaders/" + name, type: 0x78, link: "", body: Data("\(length) \(value)".utf8), mode: 0o644)
            }
            append(name: name, type: type, link: link, body: body, mode: mode)
        }
        output.append(Data(repeating: 0, count: 1024))
        let url = root.appendingPathComponent("fixture-\(UUID().uuidString).tar")
        try output.write(to: url)
        return url
    }

    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<ArchiveResult, Error>?
        private var cancelled = false
        func set(_ task: Task<ArchiveResult, Error>) { lock.withLock { self.task = task; if cancelled { task.cancel() } } }
        func cancel() { lock.withLock { cancelled = true; task?.cancel() } }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1 }
        }
        return ~crc
    }
}
