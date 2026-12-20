import AppKit
import CryptoKit
import Darwin
import Foundation
import LibArchiveBridge
import XCTest
@testable import RangeCommander

/// #193: password-protected archives. Fixtures and their passwords are upstream libarchive
/// test data (see Fixtures/README.md). Only disposable folders created here are written.
final class ArchivePasswordTests: XCTestCase {
    static let zipCrypto = "libarchive-zip-traditional-encryption.zip"
    static let zipCryptoPassword = "12345678"
    static let aes = "libarchive-zip-winzip-aes256.zip"
    static let aesPassword = "password"
    /// Wrong, but passes ZipCrypto's one-byte check for bar.txt, so libarchive decrypts garbage.
    static let verifierCollision = "wrong-328"
    static let zipCryptoHashes = [
        "bar.txt": "54e63485135eabcb2708daf6f844c4c21e32b9ce9553c48c93150568d25ad5aa",
        "foo.txt": "ea19e5dda761b3656e3e025bd6766bd71207bd618d62093f16d732193f33891e"
    ]
    static let aesHashes = ["README": "3c4bccfd3465ff9c3a37da7523a7ae092b7259980f78d3e226531cc19e2034d9"]

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ArchivePasswordTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    static func fixture(_ name: String, in directory: URL) throws -> URL {
        let source = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil))
        let copy = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// Every name in the folder, hidden staging folders included.
    static func listing(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func password(_ value: String) throws -> ArchivePassword { try XCTUnwrap(ArchivePassword(value)) }

    private func error(_ body: () throws -> Void) -> Error? {
        do { try body(); return nil } catch { return error }
    }

    private func error(_ body: () async throws -> Void) async -> Error? {
        do { try await body(); return nil } catch { return error }
    }

    private func assertError(_ error: Error?, _ expected: ArchiveBrowserError, _ path: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(error as? ArchiveBrowserError, expected, "\(path): \(error.map { "\($0)" } ?? "no error")",
                       file: file, line: line)
    }

    private func selectedStagingFolders() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("range-commander-selected-") })
    }

    @MainActor
    func testEncryptedZIPWithoutPasswordIsPasswordProtectedOnEveryPath() async throws {
        let zip = try Self.fixture(Self.zipCrypto, in: root)
        assertError(error { _ = try ArchiveIndex.open(zip) }, .passwordRequired, "browse")

        guard case .unsupported(let note) = try await ContentViewerLoader().load(FileEntry(url: zip)) else {
            return XCTFail("F3 on the archive must explain the password")
        }
        XCTAssertEqual(note, L10n.string("archive.viewer.passwordProtected"))

        // The loader removes its own private folder, whatever happens.
        let member = await error { _ = try await ArchiveContentViewerLoader(archiveURL: zip, memberPath: "bar.txt")
            .load(FileEntry(url: zip)) }
        assertError(member, .passwordRequired, "F3 member")

        let whole = try folder("whole")
        let wholeError = await error { _ = try await SystemArchiveService().extractArchive(zip, to: whole) }
        assertError(wholeError, .passwordRequired, "whole extraction")
        XCTAssertEqual(try Self.listing(whole), [])

        let stagingBefore = try selectedStagingFolders()
        // The selected entry comes after an encrypted one that is only read through.
        assertError(error { _ = try SystemArchiveService().stageSelectedEntries(
            archive: zip, paths: ["foo.txt"], expectedIdentity: try ArchiveIndex.identity(of: zip)) },
                    .passwordRequired, "selected entries")
        XCTAssertEqual(try selectedStagingFolders(), stagingBefore)

        let copy = try folder("copy")
        let plan = try ArchiveSelectionExtractionPlan(archive: zip, paths: ["foo.txt"], destination: copy, sizes: [495])
        let history = OperationHistory()
        let selectionError = await error { try await plan.execute(using: SafeFileOperations(history: history), progress: { _ in }) }
        assertError(selectionError, .passwordRequired, "F5 selected extraction")
        XCTAssertEqual(try Self.listing(copy), [])
        XCTAssertEqual(try selectedStagingFolders(), stagingBefore)
        XCTAssertFalse(history.canUndo)
    }

    @MainActor
    func testCorrectPasswordBrowsesPreviewsAndExtractsZipCryptoAndAES() async throws {
        for (name, value, hashes) in [(Self.zipCrypto, Self.zipCryptoPassword, Self.zipCryptoHashes),
                                      (Self.aes, Self.aesPassword, Self.aesHashes)] {
            let directory = try folder(name + "-work")
            let zip = try Self.fixture(name, in: directory)
            let key = try password(value)
            let index = try ArchiveIndex.open(zip, password: key)
            let items = try index.items(in: "")
            XCTAssertEqual(Set(items.map(\.name)), Set(hashes.keys), name)
            XCTAssertEqual(index.password, key)

            for item in items {
                guard case .text(let text) = try await ArchiveContentViewerLoader(
                    archiveURL: zip, memberPath: item.name, expectedIdentity: index.sourceIdentity, cachedIndex: index
                ).load(FileEntry(url: zip)) else { return XCTFail("\(name)/\(item.name) must preview as text") }
                XCTAssertEqual(SHA256.hash(data: Data(text.value.utf8)).map { String(format: "%02x", $0) }.joined(),
                               hashes[item.name], "\(name)/\(item.name) preview")
            }

            let whole = directory.appendingPathComponent("whole")
            _ = try await SystemArchiveService(password: key).extractArchive(zip, to: whole)
            XCTAssertEqual(try Self.listing(whole), hashes.keys.sorted(), name)
            for (file, hash) in hashes { XCTAssertEqual(try Self.sha256(whole.appendingPathComponent(file)), hash, "\(name)/\(file)") }

            let last = try XCTUnwrap(hashes.keys.sorted().last)
            let staged = try SystemArchiveService(password: key).stageSelectedEntries(
                archive: zip, paths: [last], expectedIdentity: index.sourceIdentity)
            defer { try? FileManager.default.removeItem(at: staged.url) }
            XCTAssertEqual(try Self.listing(staged.url), [last], name)
            XCTAssertEqual(try Self.sha256(staged.url.appendingPathComponent(last)), hashes[last], "\(name) selected")

            let copy = directory.appendingPathComponent("copy")
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
            let member = try XCTUnwrap(items.first { $0.name == last })
            let plan = try ArchiveSelectionTestSupport.plan([member], of: index, to: copy)
            XCTAssertEqual(plan.password, key)
            try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
            XCTAssertEqual(try Self.listing(copy), [last], name)
            XCTAssertEqual(try Self.sha256(copy.appendingPathComponent(last)), hashes[last], "\(name) F5")

            let selection = try ArchiveSelectionExtractionPlan(archive: zip, paths: [last], destination: directory, password: key)
            let other = directory.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            XCTAssertEqual(try selection.retargeted(to: other).password, key, "a retargeted plan keeps the password")
        }
    }

    func testWrongPasswordHasItsOwnErrorLeavesNothingAndARetrySucceeds() async throws {
        let zip = try Self.fixture(Self.zipCrypto, in: root)
        for wrong in ["not-the-password", Self.verifierCollision] {
            let key = try password(wrong)
            assertError(error { _ = try ArchiveIndex.open(zip, password: key) }, .incorrectPassword, "browse \(wrong)")
            let whole = try folder("whole-\(wrong)")
            let wholeError = await error { _ = try await SystemArchiveService(password: key).extractArchive(zip, to: whole) }
            assertError(wholeError, .incorrectPassword, "whole \(wrong)")
            XCTAssertEqual(try Self.listing(whole), [], "nothing is left by \(wrong)")
            let stagingBefore = try selectedStagingFolders()
            assertError(error { _ = try SystemArchiveService(password: key).stageSelectedEntries(
                archive: zip, paths: ["bar.txt"], expectedIdentity: try ArchiveIndex.identity(of: zip)) },
                        .incorrectPassword, "selected \(wrong)")
            XCTAssertEqual(try selectedStagingFolders(), stagingBefore)
            for message in [ArchiveBrowserError.incorrectPassword.localizedDescription, String(describing: key),
                            String(reflecting: key), "\(Mirror(reflecting: key).children.map { "\($0)" })"] {
                XCTAssertFalse(message.contains(wrong), "a password must not appear in messages or dumps")
            }
        }
        let retry = try ArchiveIndex.open(zip, password: try password(Self.zipCryptoPassword))
        XCTAssertEqual(try retry.items(in: "").count, 2)
    }

    /// ZipCrypto checks a password against one byte, so about one wrong password in 256 passes
    /// that check and fails later as a CRC or inflate error. It is still a wrong password.
    func testZipCryptoVerifierCollisionFailsAfterTheCheckAndCountsAsWrongPassword() throws {
        let zip = try Self.fixture(Self.zipCrypto, in: root)
        let fd = zip.path.withCString { open($0, O_RDONLY | O_CLOEXEC) }
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let cancellation = try XCTUnwrap(ArchiveScanCancellation())
        let reader = try XCTUnwrap(ArchiveIndex.openReader(fd, cancellation, password: try password(Self.verifierCollision)))
        defer { rc_archive_reader_close(reader) }
        var path: UnsafePointer<CChar>?
        var type: Int32 = 0
        var size: Int64 = 0
        XCTAssertEqual(rc_archive_reader_next_header(reader, &path, &type, &size, ArchiveIndex.maximumExpandedBytes), 1)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var count: Int64 = 1
        while count > 0 {
            count = buffer.withUnsafeMutableBytes { rc_archive_reader_read_data(reader, $0.baseAddress, $0.count, ArchiveIndex.maximumExpandedBytes) }
        }
        XCTAssertEqual(count, -1, "decrypting with a wrong password must fail")
        let detail = String(cString: try XCTUnwrap(rc_archive_reader_error(reader)))
        XCTAssertNotEqual(detail, "Incorrect passphrase", "the collision must pass libarchive's password check")
        XCTAssertEqual(ArchiveBrowserError.encryptionFailure(of: reader), .incorrectPassword, detail)
    }

    func testEncrypted7ZipAndRARAreUnsupportedWithoutAPrompt() async throws {
        for name in ["libarchive-7zip-encryption.7z", "libarchive-rar5-encrypted.rar"] {
            let directory = try folder(name + "-work")
            let archive = try Self.fixture(name, in: directory)
            assertError(error { _ = try ArchiveIndex.open(archive) }, .encryptionUnsupported, "browse \(name)")
            // A password changes nothing: libarchive cannot decrypt these formats.
            assertError(error { _ = try ArchiveIndex.open(archive, password: try password("12345678")) },
                        .encryptionUnsupported, "browse with a password \(name)")
            let f3 = await error { _ = try await ContentViewerLoader().load(FileEntry(url: archive)) }
            assertError(f3, .encryptionUnsupported, "F3 \(name)")
            let whole = directory.appendingPathComponent("whole")
            try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: false)
            let wholeError = await error { _ = try await SystemArchiveService().extractArchive(archive, to: whole) }
            assertError(wholeError, .encryptionUnsupported, "whole \(name)")
            XCTAssertEqual(try Self.listing(whole), [])
        }
    }

    /// PKWARE strong encryption cannot be decrypted by libarchive, even with the right password,
    /// so it must never ask for one again. One fixture encrypts only data, the other also its
    /// central directory, which fails while reading the header.
    func testPKWAREStrongEncryptionIsUnsupportedWithOrWithoutPassword() async throws {
        for name in ["libarchive-zip-strong-encryption-partially.zip", "libarchive-zip-strong-encryption-header.zip"] {
            let directory = try folder(name + "-work")
            let zip = try Self.fixture(name, in: directory)
            let key = try password("12345678")
            for candidate in [nil, key] {
                let label = "\(name) \(candidate == nil ? "without" : "with") password"
                assertError(error { _ = try ArchiveIndex.open(zip, password: candidate) }, .encryptionUnsupported, "browse \(label)")
                let whole = directory.appendingPathComponent("whole-\(candidate == nil)")
                try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: false)
                let wholeError = await error {
                    _ = try await SystemArchiveService(password: candidate).extractArchive(zip, to: whole)
                }
                assertError(wholeError, .encryptionUnsupported, "whole \(label)")
                XCTAssertEqual(try Self.listing(whole), [], label)
            }
            let f3 = await error { _ = try await ContentViewerLoader().load(FileEntry(url: zip)) }
            assertError(f3, .encryptionUnsupported, "F3 \(name)")
        }
    }

    func testEncryptionMessagesAreDistinctFromCorruption() {
        let messages = [ArchiveBrowserError.passwordRequired, .incorrectPassword, .encryptionUnsupported, .invalidArchive]
            .map(\.localizedDescription)
        XCTAssertEqual(Set(messages).count, messages.count)
        XCTAssertNil(ArchivePassword(""), "an empty password is never passed to libarchive")
    }
}

extension RangeCommanderTests {
    func testArchivePasswordPanelPromptRetriesAfterAWrongPasswordAndDropsItOnDismiss() async throws {
        let root = try temporaryDirectory()
        let zip = try ArchivePasswordTests.fixture(ArchivePasswordTests.zipCrypto, in: root)
        let model = ArchiveBrowserModel(archiveURL: zip)
        var completed = 0
        model.onLoadCompleted = { completed += 1 }
        try await waitUntil("password request") { model.passwordRequest == .required }
        XCTAssertEqual(completed, 0, "the panel waits for the password like for an expansion confirmation")
        model.submitPassword("")
        XCTAssertEqual(model.passwordRequest, .required, "an empty password is not submitted")

        model.submitPassword("not-the-password")
        try await waitUntil("wrong password") { model.passwordRequest == .incorrect }
        XCTAssertNil(model.archivePassword)
        XCTAssertNil(model.errorMessage)

        model.submitPassword(ArchivePasswordTests.zipCryptoPassword)
        try await waitUntil("archive load") { !model.isLoading }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(Set(model.items.map(\.name)), ["bar.txt", "foo.txt"])
        XCTAssertEqual(completed, 1)
        XCTAssertNotNil(model.archivePassword)
        let member = try XCTUnwrap(model.items.first { $0.name == "foo.txt" })
        XCTAssertNotNil(model.viewerLoader(for: member)?.cachedIndex?.password, "F3 of a member reuses the password")

        model.dismiss()
        XCTAssertNil(model.archivePassword, "the password lives only while the archive is open")
    }

    func testArchivePasswordStrongEncryptedZIPExtractionNeverPrompts() async throws {
        let root = try temporaryDirectory()
        let zip = try ArchivePasswordTests.fixture("libarchive-zip-strong-encryption-partially.zip", in: root)
        var prompts = 0
        AppModel.runPrompt = { _ in prompts += 1; return .alertSecondButtonReturn }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }
        let model = AppModel(previewService: InertPreviewService(), archiveService: SystemArchiveService(),
                             userDefaults: isolatedSessionDefaults())
        let destination = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        model.startExtractArchive(archive: zip, destination: destination)
        try await waitForMutationToFinish(model)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(model.errorMessage?.contains(ArchiveBrowserError.encryptionUnsupported.localizedDescription), true,
                       model.errorMessage ?? "no error")
        XCTAssertEqual(try ArchivePasswordTests.listing(destination), [])

        let browser = ArchiveBrowserModel(archiveURL: zip)
        try await waitUntil("archive load") { !browser.isLoading }
        XCTAssertNil(browser.passwordRequest)
        XCTAssertEqual(browser.errorMessage, ArchiveBrowserError.encryptionUnsupported.localizedDescription)
    }

    func testArchivePasswordPanelPromptCancelEndsBrowsing() async throws {
        let root = try temporaryDirectory()
        let zip = try ArchivePasswordTests.fixture(ArchivePasswordTests.zipCrypto, in: root)
        let model = ArchiveBrowserModel(archiveURL: zip)
        var completed = 0
        model.onLoadCompleted = { completed += 1 }
        try await waitUntil("password request") { model.passwordRequest == .required }
        model.cancelScan()
        XCTAssertNil(model.passwordRequest)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.errorMessage, ArchiveBrowserError.cancelled.localizedDescription)
        XCTAssertEqual(completed, 1)
        XCTAssertNil(model.archivePassword)
    }

    func testArchivePasswordWholeExtractionAsksInASecureFieldRetriesAndCancelLeavesNothing() async throws {
        let root = try temporaryDirectory()
        let zip = try ArchivePasswordTests.fixture(ArchivePasswordTests.zipCrypto, in: root)
        var answers: [String?] = []
        var prompts: [(title: String, secure: Bool)] = []
        AppModel.runPrompt = { alert in
            prompts.append((alert.messageText, alert.accessoryView is NSSecureTextField))
            guard !answers.isEmpty, let answer = answers.removeFirst() else { return .alertSecondButtonReturn }
            (alert.accessoryView as? NSTextField)?.stringValue = answer
            return .alertFirstButtonReturn
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }
        let model = AppModel(previewService: InertPreviewService(), archiveService: SystemArchiveService(),
                             userDefaults: isolatedSessionDefaults())

        // Cancel at the prompt: nothing is written.
        let cancelled = root.appendingPathComponent("cancelled")
        try FileManager.default.createDirectory(at: cancelled, withIntermediateDirectories: false)
        answers = [nil]
        model.startExtractArchive(archive: zip, destination: cancelled)
        try await waitForMutationToFinish(model)
        XCTAssertEqual(try ArchivePasswordTests.listing(cancelled), [])
        XCTAssertEqual(prompts.map(\.title), [L10n.string("archive.error.passwordRequired")])
        XCTAssertEqual(prompts.map(\.secure), [true])

        // A wrong password gets its own prompt, then the right one extracts.
        prompts = []
        model.presentError(nil)
        let extracted = root.appendingPathComponent("extracted")
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        answers = ["not-the-password", ArchivePasswordTests.zipCryptoPassword]
        model.startExtractArchive(archive: zip, destination: extracted)
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(prompts.map(\.title), [L10n.string("archive.error.passwordRequired"),
                                              L10n.string("archive.error.incorrectPassword")])
        // #196: the two loose files go into a folder named after the archive.
        let folder = extracted.appendingPathComponent("libarchive-zip-traditional-encryption")
        XCTAssertEqual(try ArchivePasswordTests.listing(extracted), [folder.lastPathComponent])
        XCTAssertEqual(try ArchivePasswordTests.listing(folder), ["bar.txt", "foo.txt"])
        for (file, hash) in ArchivePasswordTests.zipCryptoHashes {
            XCTAssertEqual(try ArchivePasswordTests.sha256(folder.appendingPathComponent(file)), hash)
        }
    }
}
