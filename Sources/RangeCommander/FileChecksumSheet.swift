import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct FileChecksumPresentation: Identifiable, Equatable {
    let id = UUID()
    /// One file, or several files of one folder (#207).
    let urls: [URL]

    init(urls: [URL]) {
        self.urls = urls
    }

    init(url: URL) {
        self.init(urls: [url])
    }
}

/// Chooses where a checksum list is saved: a folder and a suggested name in, a new file out.
typealias ChecksumListDestinationChooser = @MainActor (URL, String) -> URL?

/// State and work of the checksum sheet. Hashing, verification and saving run off the main
/// thread and stop on Cancel or when the sheet closes.
@MainActor @Observable
final class FileChecksumSheetModel {
    struct Row: Identifiable, Equatable {
        let url: URL
        var digest: String?
        var error: String?
        var id: URL { url }
        var name: String { url.lastPathComponent }
    }

    let urls: [URL]
    var algorithm: ChecksumAlgorithm = .sha256
    private(set) var rows: [Row]
    private(set) var error: String?
    private(set) var progress = 0.0
    private(set) var isHashing = false
    private(set) var verification: [ChecksumLineResult]?
    private(set) var verificationError: String?
    private(set) var verificationProgress = 0.0
    private(set) var isVerifying = false
    private(set) var saveMessage: String?
    private(set) var saveFailed = false
    private(set) var isSaving = false

    @ObservationIgnored private var hashTask: Task<[Row], Error>?
    @ObservationIgnored private var verifyTask: Task<[ChecksumLineResult], Error>?
    @ObservationIgnored private var saveTask: Task<Void, Error>?
    @ObservationIgnored private var hashGeneration = UUID()
    @ObservationIgnored private var verifyGeneration = UUID()
    @ObservationIgnored private var saveGeneration = UUID()
    @ObservationIgnored private let chooseDestination: ChecksumListDestinationChooser

    init(urls: [URL], chooseDestination: @escaping ChecksumListDestinationChooser = ChecksumListSavePanel.chooseDestination(folder:suggestedName:)) {
        self.urls = urls
        self.rows = urls.map { Row(url: $0) }
        self.chooseDestination = chooseDestination
    }

    var isBatch: Bool { urls.count > 1 }
    var isRunning: Bool { isHashing || isVerifying || isSaving }
    var singleResult: String? { isBatch ? nil : rows.first?.digest }
    /// The single selected file is a checksum list that can be verified.
    var canVerify: Bool { !isBatch && urls.first.flatMap(ChecksumAlgorithm.init(listFileURL:)) != nil }
    var canSave: Bool {
        isBatch && !isHashing && !isSaving && rows.allSatisfy { $0.digest != nil }
    }

    func calculate() async {
        hashTask?.cancel()
        let token = UUID()
        hashGeneration = token
        rows = urls.map { Row(url: $0) }
        error = nil
        saveMessage = nil
        progress = 0
        isHashing = true
        let urls = urls
        let selected = algorithm
        let reportProgress: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.updateHashProgress(value, token: token) }
        }
        let reportRow: @Sendable (Int, Row) -> Void = { [weak self] index, row in
            Task { @MainActor in self?.updateRow(row, at: index, token: token) }
        }
        let task = Task.detached(priority: .userInitiated) { () -> [Row] in
            var rows: [Row] = []
            for (index, url) in urls.enumerated() {
                let service = FileChecksumService(didProgress: { completed, total in
                    // Limit main-thread updates for large files.
                    guard completed == total || completed % (1024 * 1024) == 0 else { return }
                    let fraction = total == 0 ? 1 : Double(completed) / Double(total)
                    reportProgress((Double(index) + fraction) / Double(urls.count))
                })
                var row = Row(url: url)
                do {
                    row.digest = try service.checksum(at: url, algorithm: selected)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // One file: the error ends the calculation. Several: the row shows it.
                    if urls.count == 1 { throw error }
                    row.error = error.localizedDescription
                }
                rows.append(row)
                reportRow(index, row)
            }
            return rows
        }
        hashTask = task
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard hashGeneration == token, !Task.isCancelled else { return }
            rows = value
            progress = 1
        } catch {
            guard hashGeneration == token, !Task.isCancelled else { return }
            self.error = error is CancellationError ? L10n.string("checksum.cancelled") : error.localizedDescription
        }
        guard hashGeneration == token else { return }
        isHashing = false
        hashTask = nil
    }

    func verify() {
        guard canVerify, !isVerifying, let listURL = urls.first else { return }
        let token = UUID()
        verifyGeneration = token
        verification = nil
        verificationError = nil
        verificationProgress = 0
        isVerifying = true
        let reportProgress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in self?.updateVerificationProgress(Double(done) / Double(max(total, 1)), token: token) }
        }
        let task = Task.detached(priority: .userInitiated) { () -> [ChecksumLineResult] in
            try ChecksumListVerifier(didFinishLine: reportProgress).verify(listAt: listURL)
        }
        verifyTask = task
        Task { @MainActor [weak self] in
            let outcome = await task.result
            guard let self, self.verifyGeneration == token else { return }
            switch outcome {
            case .success(let results): self.verification = results
            case .failure(let error):
                self.verificationError = error is CancellationError ? L10n.string("checksum.cancelled") : error.localizedDescription
            }
            self.isVerifying = false
            self.verifyTask = nil
        }
    }

    func save() {
        guard canSave, let folder = urls.first?.deletingLastPathComponent() else { return }
        saveMessage = nil
        saveFailed = false
        let data: Data
        do {
            data = try ChecksumListWriter.contents(of: rows.compactMap { row in row.digest.map { (row.name, $0) } })
        } catch {
            showSaveResult(error.localizedDescription, failed: true)
            return
        }
        guard let destination = chooseDestination(folder, "checksums." + algorithm.listExtension) else { return }
        let token = UUID()
        saveGeneration = token
        isSaving = true
        let task = Task.detached(priority: .userInitiated) {
            try ChecksumListWriter().write(data, to: destination)
        }
        saveTask = task
        Task { @MainActor [weak self] in
            let outcome = await task.result
            guard let self, self.saveGeneration == token else { return }
            switch outcome {
            case .success: self.showSaveResult(L10n.string("checksum.save.done", destination.path), failed: false)
            case .failure(let error):
                self.showSaveResult(error is CancellationError ? L10n.string("checksum.save.cancelled") : error.localizedDescription,
                                    failed: true)
            }
            self.isSaving = false
            self.saveTask = nil
        }
    }

    /// Cancels whatever runs. A cancelled save removes its temporary file and saves nothing.
    func cancel() {
        if isHashing {
            hashTask?.cancel()
            hashTask = nil
            hashGeneration = UUID()
            isHashing = false
            error = L10n.string("checksum.cancelled")
        }
        if isVerifying {
            verifyTask?.cancel()
            verifyTask = nil
            verifyGeneration = UUID()
            isVerifying = false
            verificationError = L10n.string("checksum.cancelled")
        }
        if isSaving {
            // The worker reports the outcome: it may already have saved the list.
            saveTask?.cancel()
        }
    }

    func stopAll() {
        hashTask?.cancel()
        verifyTask?.cancel()
        saveTask?.cancel()
    }

    private func updateHashProgress(_ value: Double, token: UUID) {
        guard hashGeneration == token else { return }
        progress = value
    }

    private func updateRow(_ row: Row, at index: Int, token: UUID) {
        guard hashGeneration == token, rows.indices.contains(index) else { return }
        rows[index] = row
    }

    private func updateVerificationProgress(_ value: Double, token: UUID) {
        guard verifyGeneration == token else { return }
        verificationProgress = value
    }

    private func showSaveResult(_ message: String, failed: Bool) {
        saveMessage = message
        saveFailed = failed
    }
}

/// The save panel for a checksum list. It refuses an existing name, like archive creation;
/// the writer refuses it again when it saves.
enum ChecksumListSavePanel {
    @MainActor static func chooseDestination(folder: URL, suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = L10n.string("checksum.save.title")
        panel.directoryURL = folder
        panel.nameFieldStringValue = suggestedName
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        let validator = Validator()
        panel.delegate = validator
        let response = panel.runModal()
        return withExtendedLifetime(validator) { response == .OK ? panel.url : nil }
    }

    private final class Validator: NSObject, NSOpenSavePanelDelegate {
        func panel(_ sender: Any, validate url: URL) throws {
            try ChecksumListWriter.refuseExistingDestination(url)
        }
    }
}

struct FileChecksumSheet: View {
    let presentation: FileChecksumPresentation
    let onClose: () -> Void
    @State private var model: FileChecksumSheetModel
    @State private var expected = ""

    init(presentation: FileChecksumPresentation, onClose: @escaping () -> Void) {
        self.presentation = presentation
        self.onClose = onClose
        _model = State(initialValue: FileChecksumSheetModel(urls: presentation.urls))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.string("checksum.title")).font(.title2.weight(.semibold))
            if model.isBatch, let folder = model.urls.first?.deletingLastPathComponent() {
                Text(L10n.string("checksum.batch.summary", model.urls.count, folder.path))
                    .textSelection(.enabled).lineLimit(3)
            } else if let url = model.urls.first {
                Text(url.path).textSelection(.enabled).lineLimit(3)
            }
            Picker(L10n.string("checksum.algorithm"), selection: $model.algorithm) {
                ForEach(ChecksumAlgorithm.allCases) { algorithm in
                    Text(algorithm.rawValue).tag(algorithm)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.isSaving)
            if model.isHashing {
                ProgressView(value: model.progress).accessibilityLabel(L10n.string("checksum.calculating"))
                Text(L10n.string("checksum.calculating"))
            }
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if model.isBatch {
                ChecksumBatchTable(rows: model.rows)
            } else if let result = model.singleResult {
                ChecksumResultSection(result: result, expected: $expected)
            }
            if model.isVerifying {
                ProgressView(value: model.verificationProgress).accessibilityLabel(L10n.string("checksum.verify.running"))
                Text(L10n.string("checksum.verify.running"))
            }
            if let error = model.verificationError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let results = model.verification { ChecksumVerificationSection(results: results) }
            if let message = model.saveMessage {
                Text(message).foregroundStyle(model.saveFailed ? .red : .secondary).textSelection(.enabled)
            }
            HStack {
                if let result = model.singleResult {
                    Button(L10n.string("checksum.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result, forType: .string)
                    }
                }
                if model.canVerify {
                    Button(L10n.string("checksum.verify.action"), action: model.verify).disabled(model.isVerifying)
                }
                if model.isBatch {
                    Button(L10n.string("checksum.save.action"), action: model.save).disabled(!model.canSave)
                }
                Spacer()
                if model.isRunning {
                    Button(L10n.string("dialog.cancel"), action: model.cancel)
                }
                Button(L10n.string("dialog.close"), action: onClose).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: model.isBatch || model.verification != nil ? 680 : 560)
        .task(id: model.algorithm) { await model.calculate() }
        .onDisappear { model.stopAll() }
    }
}

private struct ChecksumBatchTable: View {
    let rows: [FileChecksumSheetModel.Row]

    var body: some View {
        Table(rows) {
            TableColumn(L10n.string("checksum.column.name")) { row in
                Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
            }
            .width(min: 120, ideal: 200)
            TableColumn(L10n.string("checksum.column.digest")) { row in
                if let digest = row.digest {
                    Text(digest).font(.system(size: 11, design: .monospaced)).lineLimit(1).textSelection(.enabled)
                } else if let error = row.error {
                    Text(error).foregroundStyle(.red).lineLimit(1).help(error)
                } else {
                    Text(L10n.string("checksum.calculating")).foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: 220)
    }
}

private struct ChecksumVerificationSection: View {
    let results: [ChecksumLineResult]

    private var summary: String {
        var counts = (ok: 0, mismatch: 0, missing: 0, other: 0)
        for result in results {
            switch result.status {
            case .ok: counts.ok += 1
            case .mismatch: counts.mismatch += 1
            case .missing: counts.missing += 1
            case .rejected, .malformed, .unreadable: counts.other += 1
            }
        }
        return L10n.string("checksum.verify.summary", counts.ok, counts.mismatch, counts.missing, counts.other)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary).textSelection(.enabled)
            Table(results) {
                TableColumn(L10n.string("checksum.column.line")) { result in
                    Text(result.line, format: .number).monospacedDigit()
                }
                .width(48)
                TableColumn(L10n.string("checksum.column.name")) { result in
                    Text(result.name).lineLimit(1).truncationMode(.middle).help(result.name)
                }
                .width(min: 120, ideal: 220)
                TableColumn(L10n.string("checksum.column.status")) { result in
                    Text(result.status.message)
                        .foregroundStyle(result.status == .ok ? .green : .red)
                        .lineLimit(1)
                        .help(result.status.message)
                }
            }
            .frame(height: 220)
        }
    }
}

private struct ChecksumResultSection: View {
    let result: String
    @Binding var expected: String

    private func normalized(_ value: String) -> String {
        value.filter { !$0.isWhitespace }.lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(result)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .textSelection(.enabled)
            TextField(L10n.string("checksum.expected"), text: $expected)
            if !normalized(expected).isEmpty {
                let matches = normalized(expected) == normalized(result)
                Label(L10n.string(matches ? "checksum.match" : "checksum.mismatch"),
                      systemImage: matches ? "checkmark.circle" : "xmark.circle")
                    .foregroundStyle(matches ? .green : .red)
            }
        }
    }
}
