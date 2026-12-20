import Foundation
import Observation
import SwiftUI

struct PermissionBits: Equatable {
    var mode: UInt16
    var octal: String { String(format: "%03o", Int(mode)) }
    static func parse(_ text: String) -> UInt16? {
        guard (text.count == 3 || (text.count == 4 && text.first == "0")),
              text.utf8.allSatisfy({ (48...55).contains($0) }),
              let value = UInt16(text, radix: 8), value <= 0o777 else { return nil }
        return value
    }
    func contains(_ bit: UInt16) -> Bool { mode & bit != 0 }
    mutating func set(_ bit: UInt16, enabled: Bool) {
        if enabled { mode |= bit } else { mode &= ~bit }
    }
}

@MainActor @Observable
final class PermissionEditorModel: Identifiable {
    let id = UUID()
    let urls: [URL]
    var targets: [PermissionTarget] = []
    var preparationFailures: [PermissionFailure] = []
    var loading = true
    var bits = PermissionBits(mode: 0o644)
    var octal = "644"
    var recursive = false
    var running = false
    var cancelling = false
    var changed = 0
    var result: PermissionResult?
    @ObservationIgnored var operation: Task<Void, Never>?
    @ObservationIgnored private var worker: Task<PermissionResult, Never>?
    @ObservationIgnored private let acquire: (PermissionEditorModel) -> Bool
    @ObservationIgnored private let finish: (PermissionResult, Bool) -> Void

    init(urls: [URL], acquire: @escaping (PermissionEditorModel) -> Bool,
         finish: @escaping (PermissionResult, Bool) -> Void) {
        self.urls = urls; self.acquire = acquire; self.finish = finish
    }

    var hasDirectories: Bool { targets.contains(where: \.isDirectory) }
    var mixed: Bool { Set(targets.map { $0.mode & 0o777 }).count > 1 }
    var canApply: Bool { !loading && !running && result == nil && !targets.isEmpty && PermissionBits.parse(octal) != nil }
    var shouldCloseAfterSuccess: Bool {
        guard let result else { return false }
        return !(recursive && hasDirectories) && !result.cancelled && result.failures.isEmpty
    }

    func load() async {
        guard loading else { return }
        let urls = urls
        let prepared = await Task.detached(priority: .utility) { PermissionService().prepare(urls) }.value
        targets = prepared.targets
        preparationFailures = prepared.failures
        if let first = targets.first { bits.mode = first.mode & 0o777; octal = bits.octal }
        loading = false
    }

    func setOctal(_ value: String) {
        octal = value
        if let mode = PermissionBits.parse(value) { bits.mode = mode }
    }

    func setBit(_ bit: UInt16, enabled: Bool) {
        bits.set(bit, enabled: enabled); octal = bits.octal
    }

    func apply() {
        guard canApply, let mode = PermissionBits.parse(octal), acquire(self) else { return }
        running = true
        let targets = targets
        let recursive = recursive && hasDirectories
        let failures = preparationFailures
        let report: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor [weak self] in self?.changed = count }
        }
        let worker = Task.detached(priority: .utility) {
            PermissionService().apply(targets, mode: mode, recursive: recursive) { count in
                report(count)
            }
        }
        self.worker = worker
        operation = Task { [self] in
            var completed = await worker.value
            completed.failures.insert(contentsOf: failures, at: 0)
            result = completed
            changed = completed.changed
            running = false
            self.worker = nil
            finish(completed, recursive)
            operation = nil
        }
    }

    func cancel() { cancelling = true; worker?.cancel() }
}

struct PermissionEditorSheet: View {
    @Bindable var editor: PermissionEditorModel
    let onClose: () -> Void
    @State private var confirmRecursive = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.string("permissions.title")).font(.title2.weight(.semibold))
            Text(editor.urls.map(\.path).joined(separator: "\n"))
                .font(.callout).textSelection(.enabled).lineLimit(3)
            if editor.loading { ProgressView() }
            else {
                PermissionControls(editor: editor).disabled(editor.running || editor.result != nil || editor.targets.isEmpty)
                if editor.running {
                    ProgressView(L10n.string("permissions.progress", editor.changed))
                }
                if let result = editor.result {
                    Text(L10n.string(result.cancelled ? "permissions.cancelled" : "permissions.completed", result.changed))
                        .textSelection(.enabled)
                }
                PermissionFailures(failures: editor.result?.failures ?? editor.preparationFailures)
            }
            HStack {
                Spacer()
                if editor.running {
                    Button(L10n.string(editor.cancelling ? "permissions.cancelling" : "dialog.cancel"), action: editor.cancel)
                        .disabled(editor.cancelling)
                } else {
                    Button(L10n.string("dialog.close"), action: onClose).keyboardShortcut(.cancelAction)
                    if editor.result == nil {
                        Button(L10n.string("permissions.apply")) {
                            if editor.recursive && editor.hasDirectories { confirmRecursive = true }
                            else { editor.apply() }
                        }
                        .keyboardShortcut(.defaultAction).disabled(!editor.canApply)
                    }
                }
            }
        }
        .padding(24).frame(width: 600)
        .task { await editor.load() }
        .onChange(of: editor.result != nil) { _, completed in
            if completed && editor.shouldCloseAfterSuccess { onClose() }
        }
        .interactiveDismissDisabled(editor.running)
        .alert(L10n.string("permissions.recursive.title"), isPresented: $confirmRecursive) {
            Button(L10n.string("dialog.cancel"), role: .cancel) {}
            Button(L10n.string("permissions.apply"), role: .destructive, action: editor.apply)
        } message: { Text(L10n.string("permissions.recursive.warning")) }
    }
}

private struct PermissionControls: View {
    @Bindable var editor: PermissionEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
                GridRow {
                    Text("")
                    Text(L10n.string("permissions.read"))
                    Text(L10n.string("permissions.write"))
                    Text(L10n.string("permissions.execute"))
                }
                PermissionRow(title: L10n.string("permissions.owner"), shift: 6, editor: editor)
                PermissionRow(title: L10n.string("permissions.group"), shift: 3, editor: editor)
                PermissionRow(title: L10n.string("permissions.others"), shift: 0, editor: editor)
            }
            HStack {
                Text(L10n.string("permissions.octal"))
                TextField("644", text: Binding(get: { editor.octal }, set: editor.setOctal))
                    .font(.system(.body, design: .monospaced)).frame(width: 80)
                    .accessibilityLabel(L10n.string("permissions.octal"))
            }
            if PermissionBits.parse(editor.octal) == nil {
                Text(L10n.string("permissions.invalid")).foregroundStyle(.red)
            }
            if editor.mixed { Text(L10n.string("permissions.mixed")).font(.callout) }
            Text(L10n.string("permissions.specialBits")).font(.footnote).foregroundStyle(.secondary)
            if editor.hasDirectories {
                Toggle(L10n.string("permissions.recursive"), isOn: $editor.recursive)
                if editor.recursive {
                    Text(L10n.string("permissions.recursive.warning")).font(.callout).foregroundStyle(.red)
                }
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let shift: Int
    @Bindable var editor: PermissionEditorModel
    var body: some View {
        GridRow {
            Text(title)
            PermissionToggle(title: title + " — " + L10n.string("permissions.read"), bit: 4 << shift, editor: editor)
            PermissionToggle(title: title + " — " + L10n.string("permissions.write"), bit: 2 << shift, editor: editor)
            PermissionToggle(title: title + " — " + L10n.string("permissions.execute"), bit: 1 << shift, editor: editor)
        }
    }
}

private struct PermissionToggle: View {
    let title: String
    let bit: UInt16
    @Bindable var editor: PermissionEditorModel
    var body: some View {
        Toggle(title, isOn: Binding(get: { editor.bits.contains(bit) }, set: { editor.setBit(bit, enabled: $0) }))
            .labelsHidden().accessibilityLabel(title)
    }
}

private struct PermissionFailures: View {
    let failures: [PermissionFailure]
    var body: some View {
        if !failures.isEmpty {
            Text(L10n.string("permissions.failures", failures.count)).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(failures) { failure in
                        Text(failure.url.path + ": " + failure.message).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 140)
        }
    }
}
