import AppKit
import Foundation
#if canImport(PDFKit)
import PDFKit
#endif
import XCTest
@testable import RangeCommander

final class ContentViewerTests: XCTestCase {
    @MainActor
    func testMultipleViewersDoNotBlockPanelCommandsAndCloseIndependently() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("viewer-windows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try isolatedTestDefaults().defaults
        let app = AppModel(userDefaults: defaults)
        app.leftPanel.navigate(to: directory)
        for name in ["first.txt", "second.txt"] { try Data(name.utf8).write(to: directory.appendingPathComponent(name)) }
        for _ in 0..<200 where app.leftPanel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        app.leftPanel.load()
        for _ in 0..<200 where app.leftPanel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        for name in ["first.txt", "second.txt"] {
            let entry = try XCTUnwrap(app.leftPanel.entries.first { $0.name == name })
            app.leftPanel.selection = [entry.id]
            app.previewSelection()
        }
        XCTAssertEqual(app.viewers.count, 2)
        XCTAssertFalse(app.hasBlockingModalPresentation)
        let first = try XCTUnwrap(app.viewers.first)
        let second = try XCTUnwrap(app.viewers.last)
        app.createTab(in: .left)
        XCTAssertEqual(app.leftTabs.count, 2)
        app.closeViewer(id: first.id)
        XCTAssertEqual(app.viewers.map(\.id), [second.id])
        let text = try await waitForText(in: second)
        XCTAssertEqual(text.value, "second.txt")
        app.closeViewer(id: second.id)
        XCTAssertTrue(app.viewers.isEmpty)
    }

    @MainActor
    func testDisconnectedVolumeInvalidatesOnlyItsViewerAndRejectsLateLoad() async throws {
        let root = try ownedTemporaryDirectory()
        let volume = root.appendingPathComponent("owned-volume", isDirectory: true)
        let counter = ContentViewerLoadCounter()
        let viewer = ContentViewerModel(entry: FileEntry(remoteURL: volume.appendingPathComponent("file.txt"),
                                                        name: "file.txt", isDirectory: false, size: 0, modified: nil),
                                        loader: CountingContentViewerLoader(counter: counter))
        viewer.startLoading()
        viewer.sourceDidUnmount(root.appendingPathComponent("owned", isDirectory: true))
        if case .failed = viewer.state { XCTFail("A sibling path is not on the disconnected volume") }
        viewer.sourceDidUnmount(volume)
        for _ in 0..<100 where await counter.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        await Task.yield()
        guard case .failed(let message) = viewer.state else { return XCTFail("Expected disconnected viewer") }
        XCTAssertEqual(message, L10n.string("viewer.error.disconnected"))
        XCTAssertFalse(viewer.canPageHex)
        viewer.startLoading()
        guard case .failed = viewer.state else { return XCTFail("An invalidated viewer must stay failed") }
    }

    func testViewerFindShortcutsAreExplicitAndDoNotCaptureOrdinaryText() {
        XCTAssertEqual(ViewerTextFindAction.show.nativeAction, .showFindInterface)
        XCTAssertEqual(ViewerTextFindAction.next.nativeAction, .nextMatch)
        XCTAssertEqual(ViewerTextFindAction.previous.nativeAction, .previousMatch)
        XCTAssertEqual(ViewerTextFindAction.shortcut(characters: "f", modifiers: .command), .show)
        XCTAssertEqual(ViewerTextFindAction.shortcut(characters: "g", modifiers: .command), .next)
        XCTAssertEqual(ViewerTextFindAction.shortcut(characters: "G", modifiers: [.command, .shift]), .previous)
        XCTAssertNil(ViewerTextFindAction.shortcut(characters: "f", modifiers: []))
        XCTAssertNil(ViewerTextFindAction.shortcut(characters: "f", modifiers: [.command, .shift]))
        XCTAssertNil(ViewerTextFindAction.shortcut(characters: "g", modifiers: [.command, .option]))
    }

    @MainActor
    func testNativeViewerFinderShowsFindBarWithoutChangingTextOrFile() throws {
        let source = "zero needle one needle two"
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("viewer-find-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(source.utf8).write(to: url)
        let scroll = ViewerSearchableText.makeScrollView(value: source)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.orderOut(nil); window.close() }
        defer { stopNativeFind(in: text) }
        let pasteboard = NSPasteboard(name: .find)
        let previousSearch = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let previousSearch { pasteboard.setString(previousSearch, forType: .string) }
        }
        pasteboard.clearContents()
        pasteboard.setString("needle", forType: .string)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        ViewerSearchableText.perform(.show, in: text)
        let container: NSTextFinderBarContainer = scroll
        XCTAssertNotNil(container.findBarView)
        XCTAssertTrue(container.isFindBarVisible)
        // The native incremental finder draws its own match indicators instead
        // of committing NSTextView.selectedRange. Visual navigation/reveal is
        // covered by independent UI verification; assert native finder wiring
        // and immutability here using its public bar-container contract.
        ViewerSearchableText.perform(.next, in: text)
        ViewerSearchableText.perform(.next, in: text)
        ViewerSearchableText.perform(.previous, in: text)
        XCTAssertFalse(text.isEditable)
        XCTAssertTrue(text.isSelectable)
        XCTAssertTrue(text.usesFindBar)
        XCTAssertTrue(text.isIncrementalSearchingEnabled)
        XCTAssertEqual(text.string, source)
        XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
    }

    @MainActor
    func testNativeViewerFinderSearchesOnlyLoadedPreviewAndDoesNotSearchPlaceholder() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("viewer-find-limit-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = Data(repeating: 0x61, count: ContentViewerParser.maxTextBytes)
        bytes.append(Data("outsidePreviewNeedle".utf8))
        try bytes.write(to: url)
        let state = try await ContentViewerLoader().load(FileEntry(url: url))
        guard case .text(let preview) = state else { return XCTFail("Expected bounded text preview") }
        XCTAssertTrue(preview.isTruncated)
        let scroll = ViewerSearchableText.makeScrollView(value: preview.value)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        defer { stopNativeFind(in: text) }
        let pasteboard = NSPasteboard(name: .find)
        let previousSearch = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let previousSearch { pasteboard.setString(previousSearch, forType: .string) }
        }
        pasteboard.clearContents()
        pasteboard.setString("outsidePreviewNeedle", forType: .string)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        ViewerSearchableText.perform(.next, in: text)
        XCTAssertEqual(text.selectedRange().length, 0)
        XCTAssertFalse(text.string.contains("outsidePreviewNeedle"))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let empty = ViewerSearchableText.makeScrollView(value: "")
        XCTAssertEqual((empty.documentView as? NSTextView)?.string, "")
    }

    func testDecodesUTF8AndUTF16() {
        let utf8 = ContentViewerParser.decodeText(Data("hello".utf8))
        XCTAssertEqual(utf8.value, "hello")
        XCTAssertEqual(utf8.encoding, "UTF-8")

        let utf16 = Data([0xFF, 0xFE, 0x68, 0x00, 0x65, 0x00, 0x6C, 0x00, 0x6C, 0x00, 0x6F, 0x00])
        XCTAssertEqual(ContentViewerParser.decodeText(utf16).value, "hello")
        XCTAssertEqual(ContentViewerParser.decodeText(utf16).encoding, "UTF-16 LE")
    }

    func testDecodeTextDoesNotMisinterpret8BitDataAsUTF16WithoutBOM() {
        // Even-length Windows-1250 / ISO-8859-2 text without NUL bytes or BOM.
        // It is decoded by the native legacy-encoding detection instead (#191).
        let cp1250 = Data([0x50, 0xF8, 0xED, 0x6C, 0x69, 0x9A, 0x20, 0x9E, 0x6C, 0x75, 0x9D, 0x6F, 0x75, 0xE8, 0x6B, 0xFD])
        XCTAssertEqual(ContentViewerParser.decodeText(cp1250).value, "Příliš žluťoučký")
        XCTAssertEqual(ContentViewerParser.decodeText(cp1250).encoding, String.localizedName(of: .windowsCP1250))
        XCTAssertFalse(ContentViewerParser.decodeText(cp1250).isLossy)
        // Bytes no legacy encoding maps cleanly are still shown, reported as lossy.
        XCTAssertTrue(ContentViewerParser.decodeText(Data([0x80, 0x81, 0x8D, 0x8F, 0x90, 0x98])).isLossy)
        // Short Windows-1250 capitals whose bytes accidentally form one valid UTF-8 pair
        // (Ú Ž = DA 8E) next to an invalid byte must not be taken for damaged UTF-8.
        let capitals = ContentViewerParser.decodeText("ÚŽASNÝ".data(using: .windowsCP1250)!)
        XCTAssertEqual(capitals.value, "ÚŽASNÝ")
        XCTAssertEqual(capitals.encoding, String.localizedName(of: .windowsCP1250))
        XCTAssertFalse(capitals.isLossy)
        // Ten bytes are too few for the native detection to be reliable; what matters
        // here is only that the text reaches it instead of lossy UTF-8.
        XCTAssertNotEqual(ContentViewerParser.decodeText("ÚŽASNÝ DEN".data(using: .windowsCP1250)!).encoding, "UTF-8")

        // BOM-less UTF-16 LE with non-UTF-8 bytes and clear NUL-byte pattern still decodes.
        let bomlessUTF16LE = Data([0x68, 0x00, 0xE9, 0x00, 0x6C, 0x00, 0x6C, 0x00, 0x6F, 0x00])
        XCTAssertEqual(ContentViewerParser.decodeText(bomlessUTF16LE).value, "héllo")
        XCTAssertEqual(ContentViewerParser.decodeText(bomlessUTF16LE).encoding, "UTF-16 LE")
    }

    func testWindows1250TextOpensAsTextNamingTheNativelyDetectedEncoding() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = "Příliš žluťoučký kůň úpěl ďábelské ódy.\nŠŤASTNÝ ŽLUŤOUČKÝ KŮŇ"
        let url = directory.appendingPathComponent("legacy.txt")
        try XCTUnwrap(original.data(using: .windowsCP1250)).write(to: url)

        guard case .text(let text) = try await ContentViewerLoader().load(try FileEntry(url: url)) else {
            return XCTFail("Windows-1250 text must open as text")
        }
        XCTAssertEqual(text.value, original)
        XCTAssertEqual(text.encoding, String.localizedName(of: .windowsCP1250))
        XCTAssertEqual(text.statusText, text.encoding)
        XCTAssertNotNil(text.hexSource)
    }

    func testMostlyUTF8TextWithStrayByteOpensAsLossyUTF8WithHex() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var bytes = Data("Příliš žluťoučký kůň".utf8)
        bytes.append(0xFF)
        bytes.append(Data(" úpěl ďábelské ódy".utf8))
        let url = directory.appendingPathComponent("damaged.txt")
        try bytes.write(to: url)

        guard case .text(let text) = try await ContentViewerLoader().load(try FileEntry(url: url)) else {
            return XCTFail("UTF-8 text with a stray byte must open as text")
        }
        XCTAssertEqual(text.value, "Příliš žluťoučký kůň\u{FFFD} úpěl ďábelské ódy")
        XCTAssertEqual(text.encoding, "UTF-8")
        XCTAssertEqual(text.statusText, L10n.string("viewer.text.lossyEncoding", "UTF-8"))
        XCTAssertNotEqual(text.statusText, "viewer.text.lossyEncoding")
        XCTAssertNotNil(text.hexSource)
    }

    func testUnicodeTextKeepsItsExactEncodingNamesAndIsNotLossy() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let le: [UInt8] = [0x68, 0x00, 0xE9, 0x00, 0x6C, 0x00, 0x6C, 0x00, 0x6F, 0x00]
        let be: [UInt8] = [0x00, 0x68, 0x00, 0xE9, 0x00, 0x6C, 0x00, 0x6C, 0x00, 0x6F]
        let cases: [(String, Data, String)] = [
            ("utf8.txt", Data("héllo".utf8), "UTF-8"),
            ("utf8-bom.txt", Data([0xEF, 0xBB, 0xBF]) + Data("héllo".utf8), "UTF-8"),
            ("utf16le-bom.txt", Data([0xFF, 0xFE] + le), "UTF-16 LE"),
            ("utf16be-bom.txt", Data([0xFE, 0xFF] + be), "UTF-16 BE"),
            ("utf16le.txt", Data(le), "UTF-16 LE"),
            ("utf16be.txt", Data(be), "UTF-16 BE")
        ]
        for (name, bytes, encoding) in cases {
            let url = directory.appendingPathComponent(name)
            try bytes.write(to: url)
            guard case .text(let text) = try await ContentViewerLoader().load(try FileEntry(url: url)) else {
                XCTFail("\(name) must open as text"); continue
            }
            XCTAssertEqual(text.value, "héllo", name)
            XCTAssertEqual(text.encoding, encoding, name)
            XCTAssertEqual(text.statusText, encoding, name)
        }
    }

    func testLargeUTF8TextTruncatedInsideMultibyteCharacterDecodesAsUTF8() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-large-utf8-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }

        // Place a 4-byte UTF-8 character across the maxTextBytes boundary (1 byte before, 3 bytes after).
        var payload = Data(repeating: 0x61, count: ContentViewerParser.maxTextBytes - 1)
        payload.append(Data("😀tail".utf8))
        try payload.write(to: url)

        let state = try await ContentViewerLoader().load(try FileEntry(url: url))
        guard case .text(let text) = state else {
            return XCTFail("Expected bounded UTF-8 text state")
        }
        XCTAssertTrue(text.isTruncated)
        XCTAssertEqual(text.encoding, "UTF-8")
        XCTAssertEqual(text.value.utf8.count, ContentViewerParser.maxTextBytes - 1)
    }

    #if canImport(PDFKit)
    @MainActor
    func testPDFViewerDoesNotResetDocumentWhenIdentityIsUnchanged() throws {
        let pdfData = makeTwoPagePDFData()
        let firstDocument = try XCTUnwrap(PDFDocument(data: pdfData))
        XCTAssertEqual(firstDocument.pageCount, 2)

        final class TrackingPDFView: PDFView {
            var documentSetCount = 0
            override var document: PDFDocument? {
                didSet { documentSetCount += 1 }
            }
        }

        let pdfView = TrackingPDFView()
        var loadedData: Data? = pdfData
        pdfView.document = firstDocument
        let secondPage = try XCTUnwrap(firstDocument.page(at: 1))
        pdfView.go(to: secondPage)
        let initialSetCount = pdfView.documentSetCount

        // Simulate SwiftUI re-render creating a new PDFDocument from the same source Data.
        let recreatedDocument = try XCTUnwrap(PDFDocument(data: pdfData))
        let viewerWithData = PDFViewer(document: recreatedDocument, sourceData: pdfData)
        viewerWithData.updateDocumentIfNeeded(in: pdfView, loadedData: &loadedData)
        XCTAssertEqual(pdfView.documentSetCount, initialSetCount)
        XCTAssertTrue(pdfView.document === firstDocument)
        XCTAssertEqual(pdfView.currentPage, secondPage)

        // Simulate direct PDFViewer(document:) update with the same PDFDocument instance.
        var nilLoadedData: Data? = nil
        let viewerWithSameDoc = PDFViewer(document: firstDocument)
        viewerWithSameDoc.updateDocumentIfNeeded(in: pdfView, loadedData: &nilLoadedData)
        XCTAssertEqual(pdfView.documentSetCount, initialSetCount)

        // Simulate switching to a genuinely different PDF document.
        let otherData = makeTwoPagePDFData()
        let otherDocument = try XCTUnwrap(PDFDocument(data: otherData))
        let viewerWithNewDoc = PDFViewer(document: otherDocument, sourceData: otherData)
        viewerWithNewDoc.updateDocumentIfNeeded(in: pdfView, loadedData: &loadedData)
        XCTAssertEqual(pdfView.documentSetCount, initialSetCount + 1)
        XCTAssertTrue(pdfView.document === otherDocument)
    }

    private func makeTwoPagePDFData() -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        for _ in 0..<2 {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }
    #endif

    func testHexPreviewIsBounded() {
        let preview = ContentViewerParser.hexPreview(Data(repeating: 0xAB, count: 513))

        XCTAssertTrue(preview.isTruncated)
        XCTAssertLessThanOrEqual(preview.value.filter(\.isNewline).count + 1, 32)
    }

    func testHexPagesReadOnlyRequestedBytesWithAbsoluteOffsets() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-hex-pages-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((0..<2_048).map { UInt8($0 % 256) }).write(to: url)
        let source = try await hexSource(at: url)

        let first = try ContentViewerHexPageReader.read(from: source, offset: 0)
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(first.byteCount, 512)
        XCTAssertEqual(first.totalBytes, 2_048)
        XCTAssertTrue(first.value.hasPrefix("00000000"))
        XCTAssertFalse(first.hasPrevious)
        XCTAssertTrue(first.hasNext)
        XCTAssertEqual(first.rangeText(locale: Locale(identifier: "en")), "Bytes 1–512 of 2,048")

        let second = try ContentViewerHexPageReader.read(from: source, offset: 512)
        XCTAssertEqual(second.byteCount, 512)
        XCTAssertTrue(second.value.hasPrefix("00000200"))
        XCTAssertTrue(second.hasPrevious)
        XCTAssertTrue(second.hasNext)

        let last = try ContentViewerHexPageReader.read(from: source, offset: 1_536)
        XCTAssertEqual(last.byteCount, 512)
        XCTAssertTrue(last.value.hasPrefix("00000600"))
        XCTAssertTrue(last.hasPrevious)
        XCTAssertFalse(last.hasNext)

        let eof = try ContentViewerHexPageReader.read(from: source, offset: 2_048)
        XCTAssertEqual(eof.byteCount, 0)
        XCTAssertFalse(eof.hasNext)
        XCTAssertEqual(eof.rangeText(locale: Locale(identifier: "en")), "No bytes · 0 bytes total")
    }

    func testHexPagesHandlePartialSmallAndEmptyFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-hex-lengths-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let partialURL = directory.appendingPathComponent("partial.bin")
        try Data((0..<517).map { UInt8($0 % 256) }).write(to: partialURL)
        let partial = try ContentViewerHexPageReader.read(from: await hexSource(at: partialURL), offset: 512)
        XCTAssertEqual(partial.byteCount, 5)
        XCTAssertEqual(partial.totalBytes, 517)
        XCTAssertEqual(partial.rangeText(locale: Locale(identifier: "en")), "Bytes 513–517 of 517")
        XCTAssertFalse(partial.hasNext)

        let smallURL = directory.appendingPathComponent("small.bin")
        try Data([0x41, 0x42, 0x43]).write(to: smallURL)
        let small = try ContentViewerHexPageReader.read(from: await hexSource(at: smallURL), offset: 0)
        XCTAssertEqual(small.byteCount, 3)
        XCTAssertEqual(small.totalBytes, 3)
        XCTAssertFalse(small.hasPrevious)
        XCTAssertFalse(small.hasNext)

        let emptyURL = directory.appendingPathComponent("empty.bin")
        try Data().write(to: emptyURL)
        let empty = try ContentViewerHexPageReader.read(from: await hexSource(at: emptyURL), offset: 0)
        XCTAssertEqual(empty.byteCount, 0)
        XCTAssertEqual(empty.totalBytes, 0)
        XCTAssertFalse(empty.hasPrevious)
        XCTAssertFalse(empty.hasNext)
        XCTAssertEqual(empty.rangeText(locale: Locale(identifier: "cs")), "Žádné bajty · celkem 0 bajtů")
    }

    @MainActor
    func testHexOffsetParsingAndPageBoundaries() {
        XCTAssertEqual(ContentViewerModel.pageOffset(for: "0", totalBytes: 1025), 0)
        XCTAssertEqual(ContentViewerModel.pageOffset(for: "511", totalBytes: 1025), 0)
        XCTAssertEqual(ContentViewerModel.pageOffset(for: "512", totalBytes: 1025), 512)
        XCTAssertEqual(ContentViewerModel.pageOffset(for: "0x400", totalBytes: 1025), 1024)
        XCTAssertNil(ContentViewerModel.pageOffset(for: "1025", totalBytes: 1025))
        XCTAssertNil(ContentViewerModel.pageOffset(for: "0xGG", totalBytes: 1025))
        XCTAssertNil(ContentViewerModel.pageOffset(for: "-1", totalBytes: 1025))
        XCTAssertNil(ContentViewerModel.pageOffset(for: "0", totalBytes: 0))
    }

    func testHexPagingRejectsFileReplacementAfterPreviewLoad() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-hex-identity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appendingPathComponent("source.bin")
        let replacement = directory.appendingPathComponent("replacement.bin")
        try Data((0..<2_048).map { UInt8($0 % 251) }).write(to: url)
        let source = try await hexSource(at: url)
        try Data(repeating: 1, count: 2_048).write(to: replacement)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: replacement, to: url)

        XCTAssertThrowsError(try ContentViewerHexPageReader.read(from: source, offset: 512)) { error in
            XCTAssertEqual(error as? ContentViewerError, .sourceChanged)
        }
    }

    func testArchiveFormatRecognizesSupportedNamesOnly() {
        XCTAssertEqual(ContentViewerParser.archiveFormat(for: URL(fileURLWithPath: "backup.zip")), .zip)
        XCTAssertEqual(ContentViewerParser.archiveFormat(for: URL(fileURLWithPath: "backup.tar.gz")), .tarGz)
        XCTAssertEqual(ContentViewerParser.archiveFormat(for: URL(fileURLWithPath: "backup.tgz")), .tarGz)
        XCTAssertNil(ContentViewerParser.archiveFormat(for: URL(fileURLWithPath: "backup.rar")))
    }

    func testArchiveViewerMatchesPanelIndex() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("hello.txt")
        try Data("hello".utf8).write(to: source)
        let zip = root.appendingPathComponent("sample.zip")
        _ = try await SystemArchiveService().createArchive([source], format: .zip, destination: zip)
        var archives = [zip]
        for name in ["tiny.tar.gz", "libarchive-7zip-copy.7z", "libarchive-rar4.rar"] {
            #if SWIFT_PACKAGE
            let fixture = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil))
            #else
            let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
            #endif
            let copy = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: copy)
            archives.append(copy)
        }
        for archive in archives {
            let index = try ArchiveIndex.open(archive)
            func paths(_ key: String, _ prefix: String) throws -> [String] {
                var result: [String] = []
                for item in try index.items(in: key) {
                    let path = prefix + item.name + (item.isDirectory ? "/" : "")
                    result.append(path)
                    if item.isDirectory { result += try paths(item.path, path) }
                }
                return result
            }
            guard case .archive(let listing) = try await ContentViewerLoader().load(FileEntry(url: archive)) else {
                XCTFail("Expected archive viewer for \(archive.lastPathComponent)")
                continue
            }
            XCTAssertEqual(listing.entries, try paths("", ""), archive.lastPathComponent)
            XCTAssertFalse(listing.isTruncated)
        }
    }

    func testLargeTextIsShownWithBoundedContent() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-large-(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0x61, count: ContentViewerParser.maxTextBytes + 128).write(to: url)

        let entry = try FileEntry(url: url)
        let state = try await ContentViewerLoader().load(entry)
        guard case .text(let text) = state else {
            return XCTFail("Expected bounded text state")
        }
        XCTAssertTrue(text.isTruncated)
        XCTAssertEqual(text.value.utf8.count, ContentViewerParser.maxTextBytes)
    }

    @MainActor
    func testBinaryFileOpensInTextModeAndCanSwitchToHex() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-binary-viewer-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([0x41, 0x00, 0xFF, 0x42]).write(to: url)

        let model = ContentViewerModel(entry: try FileEntry(url: url))
        XCTAssertEqual(model.displayMode, .text)
        model.startLoading()

        for _ in 0..<100 {
            if case .binary(let binary) = model.state {
                XCTAssertTrue(binary.text.contains("A"))
                XCTAssertTrue(binary.text.contains("�"))
                XCTAssertTrue(binary.hex.contains("41 00 FF 42"))
                XCTAssertEqual(model.displayMode, .text)
                model.displayMode = .hex
                XCTAssertEqual(model.displayMode, .hex)
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected binary viewer state")
    }

    @MainActor
    func testModelStartLoadingCompletesAndDoesNotRestart() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-viewer-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("Hello from the viewer".utf8).write(to: url)

        let counter = ContentViewerLoadCounter()
        let model = ContentViewerModel(
            entry: try FileEntry(url: url),
            loader: CountingContentViewerLoader(counter: counter)
        )
        XCTAssertTrue(isLoading(model.state))

        model.startLoading()
        model.startLoading()

        let text = try await waitForText(in: model)
        model.startLoading()

        XCTAssertEqual(text.value, "Hello from the viewer")
        XCTAssertEqual(text.statusText, "UTF-8")
        let loadCount = await counter.count
        XCTAssertEqual(loadCount, 1)
    }

    @MainActor
    func testModelStartLoadingCompletesWithProductionLoader() async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-production-viewer-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("Hello from the production loader".utf8).write(to: url)

        let model = ContentViewerModel(entry: try FileEntry(url: url))
        model.startLoading()

        let text = try await waitForText(in: model)
        XCTAssertEqual(text.value, "Hello from the production loader")
        XCTAssertEqual(text.encoding, "UTF-8")
    }

    func testProductionLoaderCompletesForDirectorySymlinkWithoutListingIt() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-symlink-viewer-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("target", isDirectory: true)
        let link = root.appendingPathComponent("link")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: directory.path)

        let state = try await ContentViewerLoader().load(try FileEntry(url: link))
        guard case .unsupported(let message) = state else {
            return XCTFail("Expected a symlinked directory to complete with an unsupported state")
        }
        XCTAssertEqual(message, L10n.string("viewer.error.linkDirectory"))
    }

    func testTruncatedTextStatusUsesDecodedEncoding() {
        let text = ContentViewerText(value: "", encoding: "UTF-8", isTruncated: true, hex: "", hexIsTruncated: false)

        XCTAssertEqual(text.statusText, L10n.string("viewer.text.truncatedEncoding", "UTF-8"))
        XCTAssertFalse(text.statusText.contains("(text.encoding)"))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("range-commander-viewer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func isLoading(_ state: ContentViewerState) -> Bool {
        if case .loading = state { return true }
        return false
    }

    @MainActor
    private func stopNativeFind(in text: NSTextView) {
        // End AppKit's asynchronous match indicators before releasing the fixture.
        let sender = NSMenuItem()
        sender.tag = NSTextFinder.Action.hideFindInterface.rawValue
        text.performFindPanelAction(sender)
        text.isIncrementalSearchingEnabled = false
        text.usesFindBar = false
    }

    private func hexSource(at url: URL) async throws -> ContentViewerHexSource {
        switch try await ContentViewerLoader().load(FileEntry(url: url)) {
        case .text(let text):
            return try XCTUnwrap(text.hexSource)
        case .binary(let binary):
            return try XCTUnwrap(binary.hexSource)
        default:
            throw ContentViewerError.failed("The file did not produce a text or binary viewer")
        }
    }

    /// A viewer that never shows text is a failure, not a skip. The wait is generous because
    /// loading runs in the background while the whole suite keeps the machine busy.
    @MainActor
    private func waitForText(in model: ContentViewerModel, timeout: Duration = .seconds(10),
                             file: StaticString = #filePath, line: UInt = #line) async throws -> ContentViewerText {
        let deadline = ContinuousClock.now + timeout
        while true {
            switch model.state {
            case .text(let text):
                return text
            case .loading:
                guard ContinuousClock.now < deadline else {
                    return try XCTUnwrap(nil, "The viewer did not finish loading within \(timeout)", file: file, line: line)
                }
                try await Task.sleep(for: .milliseconds(10))
            default:
                return try XCTUnwrap(nil, "The viewer shows \(model.state) instead of text", file: file, line: line)
            }
        }
    }
}

private actor ContentViewerLoadCounter {
    private(set) var value = 0

    var count: Int { value }

    func increment() {
        value += 1
    }
}

private struct CountingContentViewerLoader: ContentViewerLoading {
    let counter: ContentViewerLoadCounter

    func load(_ entry: FileEntry) async throws -> ContentViewerState {
        await counter.increment()
        return .text(ContentViewerText(value: "Hello from the viewer", encoding: "UTF-8", isTruncated: false,
                                       hex: "", hexIsTruncated: false))
    }
}
