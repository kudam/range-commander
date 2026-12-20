import AppKit
import Foundation
import QuickLook
@preconcurrency import QuickLookUI

enum QuickLookKeyboardShortcut {
    static func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keyCode == 16 else { return false } // Y
        return modifiers.intersection(.deviceIndependentFlagsMask) == .command
    }
}

@MainActor
protocol PreviewService: AnyObject {
    var lastError: PreviewServiceError? { get }
    func show(items: [FileEntry], from panel: PanelID)
    func close()
}

/// Compatibility implementation for AppModel's legacy injection point. F3 no
/// longer delegates to PreviewService; the native content viewer owns that flow.
@MainActor
final class InertPreviewService: PreviewService {
    private(set) var lastError: PreviewServiceError?

    func show(items: [FileEntry], from panel: PanelID) {
        lastError = nil
    }

    func close() { }
}

enum PreviewServiceError: LocalizedError, Equatable {
    case noPreviewableSelection
    case inaccessibleItem(URL)

    var errorDescription: String? {
        switch self {
        case .noPreviewableSelection:
            return L10n.string("quickLook.error.noSelection")
        case .inaccessibleItem(let url):
            return L10n.string("quickLook.error.inaccessible", url.lastPathComponent)
        }
    }
}

enum QuickLookSelection {
    /// Whether the listing shows a selected regular local file that is not a link. No file-system access.
    static func containsListedRegularLocalFile(
        in entries: [FileEntry],
        selection: Set<String>,
        isRemote: Bool
    ) -> Bool {
        guard !isRemote, !selection.isEmpty else { return false }
        return entries.contains { entry in
            guard selection.contains(entry.id), entry.url.isFileURL,
                  case .knownRegularFile = entry.selectionSize else { return false }
            return true
        }
    }

    /// Keeps the panel's rendered order; Set iteration must never determine the
    /// order in which Quick Look lets the user browse selected files.
    static func regularLocalFiles(
        in entries: [FileEntry],
        selection: Set<String>,
        isRemote: Bool
    ) -> [FileEntry] {
        guard !isRemote else { return [] }
        return entries.filter { entry in
            selection.contains(entry.id)
                && entry.url.isFileURL
                && FileContentComparisonService.isRegularFileWithoutFollowingSymlinks(at: entry.url)
        }
    }
}

/// The small Quick Look item adapter keeps Quick Look details out of the file model.
final class QuickLookPreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(entry: FileEntry) {
        previewItemURL = entry.url
        previewItemTitle = entry.name
    }
}

/// Tracks only scopes this preview flow successfully opened. A scope already
/// owned by FolderPermissionStore is never stopped by the preview service.
@MainActor
final class PreviewSecurityScopeLease {
    private(set) var scopedURLs: [URL] = []
    private let startAccessing: (URL) -> Bool
    private let stopAccessing: (URL) -> Void

    init(
        startAccessing: @escaping (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopAccessing: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) {
        self.startAccessing = startAccessing
        self.stopAccessing = stopAccessing
    }

    func beginAccessing(_ url: URL) {
        if startAccessing(url) { scopedURLs.append(url) }
    }

    func close() {
        scopedURLs.forEach(stopAccessing)
        scopedURLs.removeAll()
    }

    deinit {
        for url in scopedURLs { stopAccessing(url) }
    }
}

/// Main-thread owner of the system Quick Look panel.
///
/// The service deliberately does not create a cache, read file contents, or show
/// permission prompts. Security-scoped access is retained only while the panel is open.
@MainActor
final class QuickLookPreviewService: NSObject, PreviewService, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private(set) var activePanel: PanelID?
    private(set) var lastError: PreviewServiceError?

    private var previewItems: [QuickLookPreviewItem] = []
    private let scopeLease: PreviewSecurityScopeLease

    init(scopeLease: PreviewSecurityScopeLease? = nil) {
        self.scopeLease = scopeLease ?? PreviewSecurityScopeLease()
        super.init()
    }

    func show(items: [FileEntry], from panel: PanelID) {
        close()

        let files = items.filter {
            $0.url.isFileURL
                && FileContentComparisonService.isRegularFileWithoutFollowingSymlinks(at: $0.url)
        }
        guard !files.isEmpty else {
            lastError = items.isEmpty ? nil : .noPreviewableSelection
            return
        }

        var validEntries: [FileEntry] = []
        for entry in files {
            let url = entry.url.standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                lastError = .inaccessibleItem(url)
                continue
            }

            scopeLease.beginAccessing(url)
            validEntries.append(entry)
        }

        guard !validEntries.isEmpty else {
            close()
            if lastError == nil { lastError = .noPreviewableSelection }
            return
        }

        previewItems = validEntries.map(QuickLookPreviewItem.init)
        activePanel = panel
        let skippedItemError = lastError

        guard let quickLookPanel = QLPreviewPanel.shared() else {
            close()
            lastError = .noPreviewableSelection
            return
        }
        quickLookPanel.dataSource = self
        quickLookPanel.delegate = self
        quickLookPanel.reloadData()
        quickLookPanel.makeKeyAndOrderFront(nil)
        lastError = skippedItemError
    }

    func close() {
        if let quickLookPanel = QLPreviewPanel.shared() {
            if quickLookPanel.isVisible {
                quickLookPanel.orderOut(nil)
            }
            quickLookPanel.dataSource = nil
            quickLookPanel.delegate = nil
        }

        scopeLease.close()
        previewItems.removeAll()
        activePanel = nil
        lastError = nil
    }

}

@MainActor
extension QuickLookPreviewService {
    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int {
        previewItems.count
    }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        previewItems[index]
    }
}

@MainActor
extension QuickLookPreviewService {
    func previewPanelWillClose(_ panel: QLPreviewPanel) {
        close()
    }
}
