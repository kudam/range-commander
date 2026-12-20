import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BatchRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    let sources: [URL]
    let service: BatchRenameService
    let applyPlan: ([RenamePlanItem]) async throws -> Void
    let onApplied: () -> Void

    /// Everything that a preview depends on.
    private struct PreviewInput: Equatable, Sendable {
        let advanced: Bool
        let pattern: String
        let replacement: String
        let options: BatchRenameOptions
        let locale: Locale
        let timeZone: TimeZone
    }

    @State private var pattern = "^(.*?)(\\.[^.]+)?$"
    @State private var replacement = "$1$2"
    @State private var advanced = false
    @State private var options = BatchRenameOptions()
    @State private var plan: [RenamePlanItem] = []
    @State private var selectedPlanID: String?
    @State private var errorMessage: String?
    /// The input of the shown plan. The plan is computed off the main actor.
    @State private var planInput: PreviewInput?
    @State private var previewTask: Task<Void, Never>?
    @State private var applyTask: Task<Void, Never>?

    private var currentInput: PreviewInput {
        PreviewInput(
            advanced: advanced,
            pattern: pattern,
            replacement: replacement,
            options: options,
            locale: locale,
            timeZone: timeZone
        )
    }

    private var selectedPlanItem: RenamePlanItem? {
        plan.first { $0.id == selectedPlanID } ?? plan.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("rename.title"))
                .font(.title2)
                .bold()
            Group {
            Toggle(L10n.string("rename.advanced"), isOn: $advanced)
            if !advanced {
                BatchRenameSimpleOptionsView(options: $options, onSubmit: updatePreview)
            } else {
            HStack {
                Text("Regex")
                    .frame(width: 70, alignment: .leading)
                TextField(L10n.string("rename.pattern.placeholder"), text: $pattern)
                    .onSubmit { updatePreview() }
            }
            HStack {
                Text(L10n.string("rename.replacement"))
                    .frame(width: 70, alignment: .leading)
                TextField(L10n.string("rename.replacement.placeholder"), text: $replacement)
                    .onSubmit { updatePreview() }
            }
            }
            }
            .disabled(applyTask != nil)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            Group {
                if plan.isEmpty {
                    SecondaryEmptyState(title: L10n.string("rename.empty.title"), systemImage: "character.cursor.ibeam",
                                        message: sources.isEmpty ? L10n.string("rename.empty.message") : nil)
                } else {
                    Table(plan, selection: $selectedPlanID) {
                        TableColumn(L10n.string("rename.original")) { item in
                            Text(item.original.lastPathComponent)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .help(item.original.lastPathComponent)
                        }
                        .width(min: 240, ideal: 420, max: 800)
                        TableColumn(L10n.string("rename.candidate")) { item in
                            Text(item.candidate.lastPathComponent)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .help(item.candidate.lastPathComponent)
                        }
                        .width(min: 240, ideal: 420, max: 800)
                        TableColumn(L10n.string("rename.status")) { item in
                            Text(item.status.localizedTitle)
                                .foregroundStyle(item.status == .ready ? .green : (item.status == .conflict ? .red : .secondary))
                        }
                        .width(min: 100, ideal: 130, max: 180)
                    }
                    .alternatingRowBackgrounds(.disabled)
                }
            }
            .frame(minHeight: 180, maxHeight: .infinity)
            .secondaryContentStyle()
            if let item = selectedPlanItem {
                HStack(alignment: .top, spacing: 12) {
                    fullNameDetail(L10n.string("rename.original"), name: item.original.lastPathComponent,
                                   identifier: "rename.preview.original.fullName")
                    fullNameDetail(L10n.string("rename.candidate"), name: item.candidate.lastPathComponent,
                                   identifier: "rename.preview.candidate.fullName")
                }
            }
            HStack {
                Text(L10n.string("rename.readyCount", plan.filter(\.isExecutable).count, plan.count))
                    .foregroundStyle(.secondary)
                if applyTask != nil {
                    ProgressView().controlSize(.small)
                    Text(L10n.string("rename.inProgress")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("dialog.cancel")) { cancel() }
                Button(L10n.string("rename.apply")) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applyTask != nil || planInput != currentInput || !plan.contains(where: \.isExecutable))
            }
        }
        .padding(20)
        .frame(minWidth: 920, idealWidth: 1120, maxWidth: .infinity,
               minHeight: 620, idealHeight: 760, maxHeight: .infinity)
        .secondaryScreenStyle()
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(applyTask != nil)
        .onAppear { updatePreview() }
        .onDisappear {
            previewTask?.cancel()
            applyTask?.cancel()
        }
        .onChange(of: currentInput) { updatePreview() }
    }

    private func fullNameDetail(_ title: String, name: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(name)
                .font(.system(.body, design: .monospaced))
                .lineLimit(nil)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    /// The newest input wins: an older preview is cancelled and its result is ignored.
    private func updatePreview() {
        previewTask?.cancel()
        let input = currentInput, sources = sources, service = service
        previewTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try input.advanced
                        ? service.preview(sources: sources, pattern: input.pattern, replacement: input.replacement)
                        : service.previewSimple(
                            sources: sources,
                            options: input.options,
                            locale: input.locale,
                            timeZone: input.timeZone
                        )
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let updatedPlan):
                plan = updatedPlan
                if !updatedPlan.contains(where: { $0.id == selectedPlanID }) {
                    selectedPlanID = updatedPlan.first?.id
                }
                errorMessage = nil
            case .failure(let error):
                plan = []
                selectedPlanID = nil
                errorMessage = error.localizedDescription
            }
            planInput = input
            previewTask = nil
        }
    }

    private func apply() {
        guard applyTask == nil, planInput == currentInput else { return }
        let plan = plan
        errorMessage = nil
        applyTask = Task {
            do {
                try await applyPlan(plan)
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

private struct BatchRenameSimpleOptionsView: View {
    private static let counterStartRange = 0...999_999_999
    private static let counterStepRange = 1...1_000_000
    private static let counterDigitsRange = 1...10

    @Binding var options: BatchRenameOptions
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                TextField(L10n.string("rename.prefix"), text: $options.prefix)
                    .onSubmit(onSubmit)
                TextField(L10n.string("rename.suffix"), text: $options.suffix)
                    .onSubmit(onSubmit)
            }
            HStack(spacing: 16) {
                Picker(L10n.string("rename.nameCase"), selection: $options.nameCase) {
                    ForEach(BatchRenameOptions.NameCase.allCases, id: \.self) { nameCase in
                        Text(L10n.string("rename.nameCase.\(nameCase.rawValue)")).tag(nameCase)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("rename.simple.nameCase")

                Picker(L10n.string("rename.extensionCase"), selection: $options.extensionCase) {
                    ForEach(BatchRenameOptions.ExtensionCase.allCases, id: \.self) { extCase in
                        Text(L10n.string("rename.extensionCase.\(extCase.rawValue)")).tag(extCase)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("rename.simple.extensionCase")

                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                Picker(L10n.string("rename.counter"), selection: $options.counterPlacement) {
                    ForEach(BatchRenameOptions.Placement.allCases, id: \.self) { placement in
                        Text(L10n.string("rename.placement.\(placement.rawValue)")).tag(placement)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("rename.simple.counterPlacement")

                Group {
                    BatchRenameNumberInput(
                        title: L10n.string("rename.counter.start"),
                        value: $options.counterStart,
                        range: Self.counterStartRange,
                        fieldWidth: 80,
                        identifier: "rename.simple.counterStart",
                        onSubmit: onSubmit
                    )
                    BatchRenameNumberInput(
                        title: L10n.string("rename.counter.step"),
                        value: $options.counterStep,
                        range: Self.counterStepRange,
                        fieldWidth: 68,
                        identifier: "rename.simple.counterStep",
                        onSubmit: onSubmit
                    )
                    BatchRenameNumberInput(
                        title: L10n.string("rename.counter.digits"),
                        value: $options.counterDigits,
                        range: Self.counterDigitsRange,
                        fieldWidth: 44,
                        identifier: "rename.simple.counterDigits",
                        onSubmit: onSubmit
                    )
                }
                .disabled(options.counterPlacement == .off)

                Spacer(minLength: 0)
            }
            HStack(spacing: 16) {
                Picker(L10n.string("rename.date"), selection: $options.datePlacement) {
                    ForEach(BatchRenameOptions.Placement.allCases, id: \.self) { placement in
                        Text(L10n.string("rename.placement.\(placement.rawValue)")).tag(placement)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("rename.simple.datePlacement")

                Spacer(minLength: 0)
            }
        }
    }
}

private struct BatchRenameNumberInput: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let fieldWidth: CGFloat
    let identifier: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            TextField(title, value: $value, format: .number.grouping(.never))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: fieldWidth)
                .accessibilityIdentifier(identifier)
                .onSubmit(onSubmit)
            Stepper(title, value: $value, in: range)
                .labelsHidden()
        }
        .onChange(of: value) { _, newValue in
            let clamped = min(max(newValue, range.lowerBound), range.upperBound)
            if clamped != newValue {
                value = clamped
            }
        }
    }
}
