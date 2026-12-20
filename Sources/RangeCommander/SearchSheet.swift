import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SearchDisplayState {
    case idle, running, completed, cancelled, failed

    var emptyTitleKey: String {
        switch self {
        case .idle: return "search.empty.title"
        case .running: return "search.empty.running"
        case .completed: return "search.notFound"
        case .cancelled: return "search.cancelled"
        case .failed: return "search.failed"
        }
    }
}

struct SearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let root: URL
    let service: SearchService
    var includeHidden = false
    let onOpen: (SearchResult) -> Void

    @State private var query = ""
    @State private var regex = false
    @State private var includeFiles = true
    @State private var includeDirectories = true
    @State private var caseSensitive = false
    @State private var minimumSize = "0"
    @State private var searchContents = false
    @State private var outcome = SearchOutcome(results: [], skippedContentFiles: 0, reachedWorkLimit: false)
    @State private var selection: Set<String> = []
    @State private var isSearching = false
    @State private var displayState: SearchDisplayState = .idle
    @State private var progressText = ""
    @State private var nameProgressText: String?
    /// Kind of the search that produced `outcome`; the toggle may have changed since.
    @State private var outcomeIsContentSearch = false
    @State private var errorMessage: String?
    @State private var searchWorker: Task<SearchOutcome, any Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("search.title"))
                .font(.title2)
                .bold()
            Text(root.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack {
                TextField(L10n.string(searchContents ? "search.contentQuery" : "search.nameQuery"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runSearch() }
                    .disabled(isSearching)
                Button(L10n.string("search.run")) { runSearch() }
                    .disabled(isSearching)
                if isSearching {
                    Button(L10n.string("search.cancel")) { searchWorker?.cancel() }
                }
            }
            HStack(spacing: 16) {
                Toggle(L10n.string("search.contents"), isOn: $searchContents)
                Toggle(L10n.string(searchContents ? "search.contentRegex" : "search.regex"), isOn: Binding(
                    get: { regex },
                    set: { regex = $0 }
                ))
            }
            .disabled(isSearching)
            HStack(spacing: 16) {
                Toggle(L10n.string("search.files"), isOn: $includeFiles)
                Toggle(L10n.string("search.directories"), isOn: Binding(
                    get: { includeDirectories && !searchContents },
                    set: { includeDirectories = $0 }
                ))
                .disabled(searchContents)
            }
            .disabled(isSearching)
            HStack(spacing: 16) {
                Toggle(L10n.string("search.caseSensitive"), isOn: $caseSensitive)
                LabeledContent(L10n.string("search.minimumBytes")) {
                    TextField("0", text: $minimumSize).frame(width: 80)
                }
            }
            .disabled(isSearching)
            if searchContents {
                Text(L10n.string("search.contentLimits"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if regex {
                    Text(L10n.string("search.regexLimits"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if query.isEmpty {
                    Text(L10n.string("search.contentQueryRequired"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(L10n.string(regex ? "search.nameLimits.regex" : "search.nameLimits"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            resultsTable
            selectedContentPathDetail
            HStack {
                Text(L10n.string("search.resultCount", outcome.results.count))
                    .foregroundStyle(.secondary)
                if searchContents {
                    Text(displayState == .completed ? L10n.string("search.contentProgress", outcome.contentFilesRead, outcome.contentBytesRead) : progressText)
                        .foregroundStyle(.secondary)
                    if outcome.skippedContentFiles > 0 {
                        Text(L10n.string("search.skippedFiles", outcome.skippedContentFiles))
                            .foregroundStyle(.secondary)
                        ForEach(outcome.incompleteReasons.keys.sorted(), id: \.self) { reason in
                            Text(L10n.string("search.skipReason.\(reason)", outcome.incompleteReasons[reason, default: 0]))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let nameProgressText {
                    Text(nameProgressText)
                        .foregroundStyle(.secondary)
                }
                if outcome.reachedWorkLimit {
                    Text(L10n.string(outcomeIsContentSearch ? "search.workLimitReached" : "search.nameResultLimitReached"))
                        .foregroundStyle(.secondary)
                }
                if displayState == .completed && !query.isEmpty && outcome.results.isEmpty && outcome.skippedContentFiles == 0 && !outcome.reachedWorkLimit {
                    Text(L10n.string("search.notFound"))
                        .foregroundStyle(.secondary)
                }
                if displayState == .cancelled || (displayState == .completed && (outcome.skippedContentFiles > 0 || outcome.reachedWorkLimit)) {
                    Text(L10n.string("search.incomplete")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("dialog.cancel")) {
                    searchWorker?.cancel()
                    dismiss()
                }
                Button(L10n.string(searchContents && outcome.results.first(where: { selection.contains($0.id) })?.archiveMemberPath != nil ? "search.openArchiveMember" : "search.openResult")) {
                    if let result = outcome.results.first(where: { selection.contains($0.id) }) { onOpen(result); dismiss() }
                }
                .disabled(selection.isEmpty || (searchContents && query.isEmpty))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 820, height: 560)
        .secondaryScreenStyle()
        .onDisappear { searchWorker?.cancel() }
    }

    private var resultsTable: some View {
        Group {
            if outcome.results.isEmpty {
                SecondaryEmptyState(
                    title: L10n.string(displayState == .completed && (outcome.skippedContentFiles > 0 || outcome.reachedWorkLimit) ? "search.incomplete" : displayState.emptyTitleKey),
                    systemImage: "magnifyingglass",
                    message: displayState == .idle ? L10n.string("search.empty.message") : nil
                )
            } else if searchContents {
                Table(outcome.results, selection: $selection) {
                    TableColumn(L10n.string("table.name")) { result in Text(result.name) }
                    TableColumn(L10n.string("search.path")) { result in
                        Text(verbatim: result.relativePath(from: root))
                            .truncationMode(.head)
                            .foregroundStyle(.secondary)
                    }
                    TableColumn(L10n.string("table.size")) { result in Text(result.displaySize) }
                    TableColumn(L10n.string("search.offset")) { result in
                        if let offset = result.byteOffset { Text(L10n.string("search.byteOffset", offset)) }
                        else { Text("").foregroundStyle(.secondary) }
                    }
                    TableColumn(L10n.string("search.excerpt")) { result in
                        Text(result.excerpt ?? "")
                            .lineLimit(2)
                            .help(result.excerpt ?? "")
                    }
                }
                .alternatingRowBackgrounds(.disabled)
            } else {
                Table(outcome.results, selection: $selection) {
                    TableColumn(L10n.string("table.name")) { result in Text(result.entry.name) }
                    TableColumn(L10n.string("search.path")) { result in
                        Text(verbatim: result.relativePath(from: root))
                            .truncationMode(.head)
                            .foregroundStyle(.secondary)
                    }
                    TableColumn(L10n.string("table.size")) { result in Text(result.displaySize) }
                }
                .alternatingRowBackgrounds(.disabled)
            }
        }
        .frame(minHeight: selectedContentResult == nil ? 280 : 220)
        .secondaryContentStyle()
    }

    private var selectedContentResult: SearchResult? {
        return outcome.results.first { selection.contains($0.id) }
    }

    @ViewBuilder
    private var selectedContentPathDetail: some View {
        if let result = selectedContentResult {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.string("search.selectedPath"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal) {
                        Text(verbatim: result.displayPath)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize()
                            .textSelection(.enabled)
                    }
                    .scrollIndicators(.visible)
                    .frame(height: 18)
                }
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.displayPath, forType: .string)
                } label: {
                    Label(L10n.string("search.copyPath"), systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help(L10n.string("search.copyPath"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func runSearch() {
        guard searchContents ? includeFiles : (includeFiles || includeDirectories) else {
            errorMessage = L10n.string("search.chooseFileOrDirectory")
            return
        }
        let bytes = Int64(minimumSize.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let request = SearchRequest(
            root: root,
            query: query,
            regex: regex,
            includeFiles: includeFiles,
            includeDirectories: searchContents ? false : includeDirectories,
            minimumSize: max(0, bytes),
            caseSensitive: caseSensitive,
            searchContents: searchContents,
            includeHidden: includeHidden
        )
        isSearching = true
        displayState = .running
        errorMessage = nil
        progressText = L10n.string("search.contentProgress", 0, 0)
        nameProgressText = searchContents ? nil : L10n.string("search.nameProgress", 0)
        outcomeIsContentSearch = searchContents
        outcome = SearchOutcome(results: [], skippedContentFiles: 0, reachedWorkLimit: false)
        selection = []
        let progress = SearchProgressBox()
        let worker = Task.detached(priority: .userInitiated) {
            try service.search(request) { files, bytes in progress.update(files: files, bytes: bytes) }
        }
        searchWorker = worker
        let isContentSearch = searchContents
        Task { @MainActor in
            while isSearching {
                showProgress(progress.snapshot(), contents: isContentSearch)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        Task { @MainActor in
            defer {
                searchWorker = nil
                isSearching = false
            }
            do {
                outcome = try await worker.value
                if !isContentSearch { showProgress(progress.snapshot(), contents: false) }
                displayState = .completed
            } catch is CancellationError {
                showProgress(progress.snapshot(), contents: isContentSearch)
                displayState = .cancelled
            } catch {
                showProgress(progress.snapshot(), contents: isContentSearch)
                displayState = .failed
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Content search shows files and bytes read; name search shows visited items.
    private func showProgress(_ snapshot: (files: Int, bytes: Int64), contents: Bool) {
        if contents {
            progressText = L10n.string("search.contentProgress", snapshot.files, snapshot.bytes)
        } else {
            nameProgressText = L10n.string("search.nameProgress", snapshot.files)
        }
    }
}
