import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SingleRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: URL
    let service: BatchRenameService
    let applyPlan: ([RenamePlanItem]) async throws -> Void
    let onApplied: () -> Void

    @State private var name: String
    @State private var selection: TextSelection?
    @FocusState private var nameFocused: Bool
    /// The preview and the name it was computed for. It is computed off the main actor.
    @State private var preview: (name: String, plan: RenamePlanItem)?
    @State private var previewTask: Task<Void, Never>?
    @State private var applyTask: Task<Void, Never>?
    @State private var errorMessage: String?

    /// Nil until the preview for the current name is ready.
    private var plan: RenamePlanItem? { preview?.name == name ? preview?.plan : nil }

    init(source: URL, service: BatchRenameService, applyPlan: @escaping ([RenamePlanItem]) async throws -> Void, onApplied: @escaping () -> Void) {
        self.source = source
        self.service = service
        self.applyPlan = applyPlan
        self.onApplied = onApplied
        let name = source.lastPathComponent
        _name = State(initialValue: name)
        _selection = State(initialValue: TextSelection(range: Self.initialSelection(name: name, isDirectory: (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("rename.single.title"))
                .font(.title2)
                .bold()
            TextField(L10n.string("field.name"), text: $name, selection: $selection)
                .focused($nameFocused)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L10n.string("rename.candidate"))
                .disabled(applyTask != nil)
                .onChange(of: name) { _, _ in updatePreview() }
            if source.pathExtension.isEmpty == false {
                Text(L10n.string("rename.single.extensionHint"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if preview?.plan.status == .conflict {
                Text(L10n.string("rename.single.conflict"))
                    .foregroundStyle(.red)
            } else if preview?.plan.status == .invalid {
                Text(L10n.string("rename.single.invalid"))
                    .foregroundStyle(.red)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            HStack {
                if applyTask != nil {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("rename.inProgress")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("dialog.cancel")) { cancel() }
                Button(L10n.string("rename.apply")) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applyTask != nil || plan?.isExecutable != true)
            }
        }
        .padding(20)
        .frame(width: 420)
        .secondaryScreenStyle()
        .interactiveDismissDisabled(applyTask != nil)
        .onAppear {
            nameFocused = true
            updatePreview()
        }
        .onDisappear {
            previewTask?.cancel()
            applyTask?.cancel()
        }
    }

    static func initialSelection(name: String, isDirectory: Bool) -> Range<String.Index> {
        guard !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex,
              name.index(after: dot) != name.endIndex else { return name.startIndex..<name.endIndex }
        return name.startIndex..<dot
    }

    /// The newest name wins: an older preview is cancelled and its result is ignored.
    private func updatePreview() {
        errorMessage = nil
        previewTask?.cancel()
        let source = source, service = service, newName = name
        previewTask = Task {
            let plan = await Task.detached(priority: .userInitiated) {
                service.previewSingle(source: source, newName: newName)
            }.value
            guard !Task.isCancelled else { return }
            preview = (newName, plan)
            previewTask = nil
        }
    }

    private func apply() {
        guard applyTask == nil, let plan else { return }
        errorMessage = nil
        applyTask = Task {
            do {
                try await applyPlan([plan])
                applyTask = nil
                onApplied()
                dismiss()
            } catch is CancellationError {
                applyTask = nil
                dismiss()
            } catch {
                applyTask = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Before the rename has started nothing changes. A rename that has started finishes first.
    private func cancel() {
        if let applyTask { applyTask.cancel() } else { dismiss() }
    }
}
