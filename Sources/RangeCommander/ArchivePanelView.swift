import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ArchivePanelTableRow: Identifiable, Hashable {
    let archivePath: String
    let displayPath: String
    let entry: FileEntry
    let canPreview: Bool

    var id: String { entry.id }

    static func archive(_ item: ArchiveItem, parentComponents: [String] = []) -> ArchivePanelTableRow {
        let kind: String
        let size: Int64
        let displaySize: String?
        let canPreview: Bool
        switch item.kind {
        case .directory:
            kind = L10n.string("file.directory")
            size = 0
            displaySize = nil
            canPreview = false
        case .file:
            kind = L10n.string("file.file")
            size = Int64(clamping: item.size)
            displaySize = nil
            canPreview = true
        case .link:
            kind = L10n.string("archive.entry.link")
            size = 0
            displaySize = "—"
            canPreview = false
        case .special:
            kind = L10n.string("archive.entry.special")
            size = 0
            displaySize = "—"
            canPreview = false
        }
        let displayPath = (parentComponents + [item.name]).joined(separator: "/")
        return make(path: item.path, displayPath: displayPath, name: item.name, isDirectory: item.isDirectory,
                    size: size, modified: item.modified, kind: kind, displaySize: displaySize, canPreview: canPreview)
    }

    static func selectedRowIDs(paths: Set<String>, rows: [ArchivePanelTableRow]) -> Set<String> {
        Set(rows.lazy.filter { paths.contains($0.archivePath) }.map(\.id))
    }

    static func selectedPaths(rowIDs: Set<String>, rows: [ArchivePanelTableRow]) -> Set<String> {
        Set(rows.lazy.filter { rowIDs.contains($0.id) }.map(\.archivePath))
    }

    private static func make(
        path: String,
        displayPath: String,
        name: String,
        isDirectory: Bool,
        size: Int64,
        modified: Date?,
        kind: String,
        displaySize: String?,
        canPreview: Bool
    ) -> ArchivePanelTableRow {
        // Archive member IDs are encoded into a synthetic URL. The URL is used
        // only as a stable NSTableView row identity and never reaches file I/O.
        let token = Data(path.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let url = URL(fileURLWithPath: "/.__range_commander_archive_entries__/\(token)/\(name)")
        let entry = FileEntry(remoteURL: url, name: name, isDirectory: isDirectory,
                              size: size, modified: modified, displayKind: kind, displaySize: displaySize, isRegularFile: canPreview)
        return ArchivePanelTableRow(archivePath: path, displayPath: displayPath, entry: entry, canPreview: canPreview)
    }
}

private struct ArchivePanelFileTable: View {
    let rows: [ArchivePanelTableRow]
    @Binding var selection: Set<String>
    let filterQuery: String
    let quickSearchPreviewID: String?
    let onFocusChange: (String?) -> Void
    let showsParentRow: Bool
    let parentRowSelected: Bool
    let isActive: Bool
    let colorScheme: ColorScheme
    let onActivate: () -> Void
    let onGoParent: () -> Void
    let onParentSelection: (Bool) -> Void
    let onOpen: (String) -> Void
    let onPreview: (String) -> Void
    let onExtractSelection: () -> Void
    let extractionUnavailableReason: String?
    let sortOrder: FileSortOrder
    let onSort: (FileSortKey, Bool) -> Void
    let dropEndpoint: FileTableDropEndpoint
    var acceptsDrops: (PanelID) -> Bool = { _ in true }
    let onExternalDropRejected: (String) -> Void
    let panelAccessibilityLabel: String
    var revealSelectionRequest: UUID? = nil
    var tableFocusRequest: TableFocusRequest? = nil

    private var fileSelection: Binding<Set<String>> {
        Binding(
            get: { ArchivePanelTableRow.selectedRowIDs(paths: selection, rows: rows) },
            set: { selection = ArchivePanelTableRow.selectedPaths(rowIDs: $0, rows: rows) }
        )
    }

    private var visibleRows: [ArchivePanelTableRow] {
        rows.filter { QuickSearch.matches(query: filterQuery, name: $0.entry.name) }
    }

    private var selectedRows: [ArchivePanelTableRow] {
        let paths = selection
        return visibleRows.filter { paths.contains($0.archivePath) }
    }

    var body: some View {
        FileTableView(
            entries: FileEntrySorting.sorted(visibleRows.map(\.entry), by: sortOrder),
            panelID: dropEndpoint.panelID,
            selection: fileSelection,
            showsParentRow: showsParentRow,
            parentRowSelected: parentRowSelected,
            quickSearchPreviewID: quickSearchPreviewID,
            quickSearchQuery: filterQuery,
            isActive: isActive,
            exportCapability: .unavailable,
            dropEndpoint: dropEndpoint,
            acceptsDrops: acceptsDrops,
            onExternalDropRejected: onExternalDropRejected,
            colorScheme: colorScheme,
            onActivate: onActivate,
            onGoParent: onGoParent,
            onParentSelection: onParentSelection,
            onOpen: { entry in
                guard let row = rows.first(where: { $0.id == entry.id }), row.entry.isDirectory || row.canPreview else { return }
                onOpen(row.archivePath)
            },
            sortOrder: sortOrder,
            onSort: onSort,
            onFocusChange: onFocusChange,
            tableFocusRequest: tableFocusRequest,
            revealSelectionRequest: revealSelectionRequest,
            panelAccessibilityLabel: panelAccessibilityLabel
        )
        .contextMenu {
            let selectedRows = self.selectedRows
            Button(L10n.string("action.open")) {
                if let row = self.selectedRows.first { onOpen(row.archivePath) }
            }
            .disabled(selectedRows.count != 1 || !(selectedRows[0].entry.isDirectory
                || (selectedRows[0].canPreview && ArchiveIndex.isBrowsableExtension(URL(fileURLWithPath: selectedRows[0].entry.name)))))
            Button(L10n.string("action.viewer")) {
                if let row = self.selectedRows.first { onPreview(row.archivePath) }
            }
            .disabled(selectedRows.count != 1 || !selectedRows[0].canPreview)
            .help(selectedRows.count == 1 && !selectedRows[0].canPreview
                  ? L10n.string("archive.panel.previewUnavailable")
                  : L10n.string("quickLook.help"))
            Button(L10n.string("action.edit")) {}
                .disabled(true)
                .help(L10n.string("edit.disabled.archive"))
            Text(L10n.string("edit.disabled.archive"))
            Button(L10n.string("checksum.action")) {}.disabled(true)
                .help(L10n.string("checksum.unavailable.archive"))
            Text(L10n.string("checksum.unavailable.archive"))
            Divider()
            if let reason = extractionUnavailableReason, !selectedRows.isEmpty {
                Text(reason)
            }
            Button(L10n.string("archive.selected.extract"), action: onExtractSelection)
                .disabled(extractionUnavailableReason != nil)
                .help(extractionUnavailableReason ?? L10n.string("archive.selected.title"))
            Divider()
            Button(L10n.string("context.copyPath")) {
                guard let row = self.selectedRows.first else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.displayPath, forType: .string)
            }
            .disabled(selectedRows.count != 1)
        }
    }
}

struct ArchivePanelContents: View {
    let model: ArchiveBrowserModel
    @Binding var selection: Set<String>
    let filterQuery: String
    let quickSearchPreviewID: String?
    let onFocusChange: (String?) -> Void
    let isActive: Bool
    let parentRowSelected: Bool
    let sortOrder: FileSortOrder
    let onActivate: () -> Void
    let onGoParent: () -> Void
    let onParentSelection: (Bool) -> Void
    let onSort: (FileSortKey, Bool) -> Void
    let onOpenSelection: () -> Void
    var onPreviewSelection: (() -> Void)? = nil
    let onExtractSelection: () -> Void
    let extractionUnavailableReason: String?
    let dropEndpoint: FileTableDropEndpoint
    var acceptsDrops: (PanelID) -> Bool = { _ in true }
    let onExternalDropRejected: (String) -> Void
    let panelAccessibilityLabel: String
    var revealSelectionRequest: UUID? = nil
    var tableFocusRequest: TableFocusRequest? = nil
    /// Runs when the archive's list appears, e.g. after loading, so it can ask for the keys.
    var onListingAppear: () -> Void = {}
    var nestedExtractionProgress: PanelModel.NestedArchiveExtractionProgress? = nil
    var onCancelNestedExtraction: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let progress = nestedExtractionProgress {
            VStack(spacing: 12) {
                if progress.totalBytes > 0 {
                    ProgressView(
                        value: Double(min(progress.extractedBytes, progress.totalBytes)),
                        total: Double(progress.totalBytes)
                    )
                    .frame(maxWidth: 300)
                } else {
                    ProgressView()
                }
                Text(L10n.string("archive.nested.extracting", progress.name))
                if progress.totalBytes > 0 {
                    Text(L10n.string(
                        "archive.nested.extractingBytes",
                        FileEntry.formattedSize(Int64(clamping: progress.extractedBytes)),
                        FileEntry.formattedSize(Int64(clamping: progress.totalBytes))
                    ))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                Button(L10n.string("dialog.cancel"), action: onCancelNestedExtraction)
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onExitCommand(perform: onCancelNestedExtraction)
        } else if let request = model.passwordRequest {
            ArchivePasswordPrompt(request: request, onSubmit: model.submitPassword, onCancel: model.cancelScan)
        } else if model.expansionToConfirm != nil {
            VStack(spacing: 12) {
                Text(L10n.string("archive.expansion.warning"))
                Button(L10n.string("archive.expansion.continue")) { model.approveExpansion() }
                Button(L10n.string("dialog.cancel")) { model.cancelScan() }
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text(L10n.string("archive.index.progress", model.indexedEntries))
                Button(L10n.string("dialog.cancel")) { model.cancelScan() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.errorMessage {
            Text(error).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ArchivePanelFileTable(
                rows: model.visibleItems.map { ArchivePanelTableRow.archive($0, parentComponents: model.currentPathComponents) },
                selection: $selection,
                filterQuery: filterQuery,
                quickSearchPreviewID: quickSearchPreviewID,
                onFocusChange: onFocusChange,
                showsParentRow: true,
                parentRowSelected: parentRowSelected,
                isActive: isActive,
                colorScheme: colorScheme,
                onActivate: onActivate,
                onGoParent: onGoParent,
                onParentSelection: onParentSelection,
                onOpen: { path in
                    selection = [path]
                    onOpenSelection()
                },
                onPreview: { path in
                    selection = [path]
                    (onPreviewSelection ?? onOpenSelection)()
                },
                onExtractSelection: onExtractSelection,
                extractionUnavailableReason: extractionUnavailableReason,
                sortOrder: sortOrder,
                onSort: onSort,
                dropEndpoint: dropEndpoint,
                acceptsDrops: acceptsDrops,
                onExternalDropRejected: onExternalDropRejected,
                panelAccessibilityLabel: panelAccessibilityLabel,
                revealSelectionRequest: revealSelectionRequest,
                tableFocusRequest: tableFocusRequest
            )
            .onAppear(perform: onListingAppear)
        }
    }
}

/// Asks for the password of an encrypted ZIP inside the panel. The typed text stays in this
/// view's state only until it is submitted or the prompt goes away.
private struct ArchivePasswordPrompt: View {
    let request: ArchivePasswordRequest
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    @State private var password = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 12) {
            Text(L10n.string(request == .incorrect ? "archive.error.incorrectPassword" : "archive.error.passwordRequired"))
            SecureField(L10n.string("archive.password.field"), text: $password)
                .frame(maxWidth: 280)
                .focused($isFocused)
                .onSubmit(submit)
                .onExitCommand(perform: onCancel)
            HStack {
                Button(L10n.string("dialog.cancel"), action: onCancel)
                Button(L10n.string("archive.password.open"), action: submit)
                    .disabled(password.isEmpty)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { isFocused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        let value = password
        password = ""
        onSubmit(value)
    }
}

/// Continue the active pane's border around its selected tab, leaving the
/// bottom open so the tab and panel read as one surface.
