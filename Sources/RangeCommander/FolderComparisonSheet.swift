import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderComparisonRowCopyAvailability {
    let leftToRightPaths: Set<String>
    let rightToLeftPaths: Set<String>
    let selectorsDisabled: Bool

    init(result: FolderComparisonResult, copyFlowActive: Bool, isStale: Bool) {
        func copyablePaths(_ direction: FolderCopyDirection) -> Set<String> {
            guard let plan = try? FolderCopyService().makePlan(from: result, direction: direction) else { return [] }
            return Set(plan.files.map(\.relativePath))
        }
        leftToRightPaths = copyablePaths(.leftToRight)
        rightToLeftPaths = copyablePaths(.rightToLeft)
        selectorsDisabled = copyFlowActive || isStale
    }
}
struct FolderComparisonSheet: View {
    @State private var selectedDifferenceID: String?
    @State private var sortOrder = [KeyPathComparator(\FolderComparisonDifference.relativePath)]

    let presentation: FolderComparisonPresentation
    let onCancel: () -> Void
    let onClose: () -> Void
    let onBeginCopy: () -> Void
    let onBeginUpdate: () -> Void
    let onBeginMirror: () -> Void
    let onChooseCopyDirection: (FolderCopyDirection) -> Void
    let onConfirmCopy: () -> Void
    let onCancelCopy: () -> Void
    let onCopyRow: (String, FolderCopyDirection) -> Void
    let onPreviewSelection: ([String: FolderCopyDirection]) -> Void
    @State private var rowSelections: [String: FolderCopyDirection] = [:]
    let onRefresh: () -> Void
    let canChangeOptions: Bool
    /// Re-runs the comparison with (includeHiddenEntries, compareFileContents).
    let onSetOptions: (Bool, Bool) -> Void

    private var isRunning: Bool {
        switch presentation.status {
        case .scanning, .requestingPermission: true
        case .completed, .failed, .cancelled: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("comparison.title"))
                .font(.title2.bold())

            HStack(alignment: .top, spacing: 12) {
                rootHeader(side: .left, path: presentation.snapshot.leftRoot.path)
                rootHeader(side: .right, path: presentation.snapshot.rightRoot.path)
            }

            HStack(spacing: 16) {
                Toggle(L10n.string("comparison.option.compareContents"), isOn: Binding(
                    get: { presentation.snapshot.compareFileContents },
                    set: { onSetOptions(presentation.snapshot.includeHiddenEntries, $0) }
                ))
                Toggle(L10n.string("comparison.option.includeHidden"), isOn: Binding(
                    get: { presentation.snapshot.includeHiddenEntries },
                    set: { onSetOptions($0, presentation.snapshot.compareFileContents) }
                ))
            }
            .toggleStyle(.checkbox)
            .disabled(!canChangeOptions)

            Text(L10n.string(presentation.snapshot.compareFileContents
                ? "comparison.contentsDisclaimer" : "comparison.metadataDisclaimer"))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
            if case .preview = presentation.copyFlow {
                copyFlowContent
            } else {
                statusContent
                copyFlowContent
            }
            HStack {
                Spacer()
                if isRunning {
                    Button(L10n.string("dialog.cancel"), action: onCancel)
                } else {
                    Button(L10n.string("comparison.close"), action: onClose)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 820, idealWidth: 960, maxWidth: .infinity, minHeight: 480, idealHeight: 620, maxHeight: .infinity)
        .secondaryScreenStyle()
        .background(ComparisonKeyEventBridge(handler: handleArrowKey))
        .presentationSizing(.fitted)
        .onChange(of: presentation.runID) {
            // Row choices and the selected row belong to the previous result.
            rowSelections = [:]
            selectedDifferenceID = nil
        }
    }

    @ViewBuilder
    private var copyFlowContent: some View {
        if let flow = presentation.copyFlow {
            switch flow {
        case .choosingDirection:
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("folderCopy.chooseDirection")).font(.headline)
                HStack {
                    Button(L10n.string("folderCopy.leftToRight")) { onChooseCopyDirection(.leftToRight) }
                    Button(L10n.string("folderCopy.rightToLeft")) { onChooseCopyDirection(.rightToLeft) }
                    Button(L10n.string("dialog.cancel"), action: onCancelCopy)
                }
            }
        case .choosingUpdateDirection:
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("folderSync.chooseDirection")).font(.headline)
                Text(L10n.string("folderSync.noDeletionNotice")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(L10n.string("folderCopy.leftToRight")) { onChooseCopyDirection(.leftToRight) }
                    Button(L10n.string("folderCopy.rightToLeft")) { onChooseCopyDirection(.rightToLeft) }
                    Button(L10n.string("dialog.cancel"), action: onCancelCopy)
                }
            }
        case .choosingMirrorDirection:
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("folderMirror.chooseDirection")).font(.headline)
                Text(L10n.string("folderMirror.warning")).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(L10n.string("folderCopy.leftToRight")) { onChooseCopyDirection(.leftToRight) }
                    Button(L10n.string("folderCopy.rightToLeft")) { onChooseCopyDirection(.rightToLeft) }
                    Button(L10n.string("dialog.cancel"), action: onCancelCopy)
                }
            }
        case .scanning:
            HStack { ProgressView(); Text(L10n.string("folderCopy.rescanning")) }
        case .preview(let plan):
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.string("folderCopy.previewTitle")).font(.headline)
                Text(L10n.string(plan.selectionDirections == nil ? (plan.direction == .leftToRight ? "folderCopy.leftToRight" : "folderCopy.rightToLeft") : "comparison.selectionDirections"))
                    .font(.subheadline.weight(.semibold))
                Text(L10n.string("folderCopy.previewRoots", plan.sourceRoot.path, plan.destinationRoot.path))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Text(L10n.string("folderCopy.previewSummary", Int64(plan.copiedFileCount),
                    FileEntry.formattedSize(plan.totalBytes), Int64(plan.skippedCount)))
                if plan.isUpdate {
                    Text(L10n.string("folderSync.previewSummary", Int64(plan.createdDirectoryCount)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if plan.isMirror {
                    Text(L10n.string("folderMirror.previewSummary", Int64(plan.createdDirectoryCount),
                        Int64(plan.mirrorQuarantineCount)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(plan.directories, id: \.relativePath) { directory in
                            Label("\(L10n.string("folderSync.createDirectory")) · \(directory.relativePath)", systemImage: "folder.badge.plus")
                                .help(directory.destinationURL.path)
                        }
                        ForEach(plan.files, id: \.relativePath) { file in
                            Label("\(L10n.string((file.direction ?? plan.direction) == .leftToRight ? "comparison.copyRow.compactRight" : "comparison.copyRow.compactLeft")) · \(file.relativePath)\(file.destinationFingerprint == nil ? "" : " · " + L10n.string("comparison.targetConflict"))",
                                  systemImage: (file.direction ?? plan.direction) == .leftToRight ? "arrow.right.circle" : "arrow.left.circle")
                                .help(file.destinationURL.path)
                                .accessibilityLabel("\(file.relativePath), \(file.destinationURL.path)")
                        }
                        ForEach(plan.skipped) { item in
                            Label("\(item.relativePath) — \(skipReason(item.reason))", systemImage: "minus.circle")
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("\(item.relativePath), \(skipReason(item.reason))")
                        }
                        ForEach(plan.mirrorQuarantines, id: \.relativePath) { item in
                            Label("\(L10n.string("folderMirror.quarantine")) · \(item.relativePath)",
                                  systemImage: "archivebox")
                                .foregroundStyle(.orange)
                                .help(L10n.string("folderMirror.quarantineHelp"))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                .frame(minHeight: 100, maxHeight: .infinity)
                .secondaryContentStyle()
                HStack {
                    Button(L10n.string("dialog.cancel"), action: onCancelCopy)
                    Spacer()
                    Button(L10n.string(
                        plan.isMirror ? "folderMirror.reviewDeletion" :
                            (plan.isUpdate ? "folderSync.confirm" :
                                (plan.selectionDirections == nil ? (plan.direction == .leftToRight ? "folderCopy.confirm.leftToRight" : "folderCopy.confirm.rightToLeft") : "comparison.confirmSelection")),
                        Int64(plan.copiedItemCount)
                    )) { onConfirmCopy() }
                        .disabled(plan.files.isEmpty && plan.directories.isEmpty && plan.mirrorQuarantines.isEmpty)
                }
            }
        case .awaitingMirrorConsent(let plan):
            VStack(alignment: .leading, spacing: 10) {
                Label(L10n.string("folderMirror.finalConsentTitle"), systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text(L10n.string("folderMirror.finalConsentBody",
                    plan.direction == .leftToRight ? L10n.string("folderCopy.leftToRight") : L10n.string("folderCopy.rightToLeft"),
                    plan.sourceRoot.path, plan.destinationRoot.path, Int64(plan.mirrorQuarantineCount)))
                    .textSelection(.enabled)
                HStack {
                    Button(L10n.string("dialog.cancel"), action: onCancelCopy)
                    Spacer()
                    Button(L10n.string("folderMirror.confirm")) { onConfirmCopy() }
                        .disabled(plan.files.isEmpty && plan.directories.isEmpty && plan.mirrorQuarantines.isEmpty)
                }
            }
        case .queued(let count):
            Label(L10n.string("folderCopy.queued", Int64(count)), systemImage: "clock")
        case .completed(let copied, let skipped):
            Label(L10n.string("folderCopy.completed", Int64(copied), Int64(skipped)), systemImage: "checkmark.circle")
        case .cancelled:
            Label(L10n.string("folderCopy.cancelledWithRollback"), systemImage: "xmark.circle")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func skipReason(_ reason: FolderCopySkipReason) -> String {
        L10n.string("folderCopy.skip.\(reason.rawValue)")
    }

    @ViewBuilder
    private var statusContent: some View {
        switch presentation.status {
        case .scanning(let progress):
            HStack(spacing: 10) {
                ProgressView()
                Text(progress.map(progressDescription) ?? L10n.string("comparison.progress.preparing"))
                    .accessibilityLabel(progress.map(progressDescription) ?? L10n.string("comparison.progress.preparing"))
            }
        case .requestingPermission(let side, let url):
            HStack(spacing: 10) {
                ProgressView()
                Text(L10n.string(
                    "comparison.requestingPermission",
                    L10n.string(side == .left ? "panel.left" : "panel.right"),
                    url.path
                ))
            }
        case .completed(let result):
            completedContent(result)
        case .failed(let error):
            Label(
                error.localizedMessage,
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.red)
            .textSelection(.enabled)
        case .cancelled:
            Text(L10n.string("comparison.cancelled"))
                .accessibilityLabel(L10n.string("comparison.cancelled"))
        }
    }

    @ViewBuilder
    private func completedContent(_ result: FolderComparisonResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if result.differences.isEmpty {
                let noDifferences = L10n.string(result.snapshot.compareFileContents
                    ? "comparison.noDifferences.contents" : "comparison.noDifferences")
                Label(noDifferences, systemImage: "checkmark.circle")
                    .accessibilityLabel(noDifferences)
            } else {
                HStack(spacing: 14) {
                    Text(L10n.string("comparison.summary.onlyLeft", Int64(result.onlyLeftCount)))
                    Text(L10n.string("comparison.summary.onlyRight", Int64(result.onlyRightCount)))
                    Text(L10n.string("comparison.summary.typeMismatch", Int64(result.typeMismatchCount)))
                    Text(L10n.string(result.snapshot.compareFileContents
                        ? "comparison.summary.contentMismatch" : "comparison.summary.metadataMismatch",
                        Int64(result.metadataMismatchCount)))
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
                Text(L10n.string("comparison.differencesTitle"))
                    .font(.headline)
                let differences = result.differences.sorted(using: sortOrder)
                let rowCopyAvailability = FolderComparisonRowCopyAvailability(
                    result: result,
                    copyFlowActive: presentation.copyFlow != nil,
                    isStale: presentation.isStale
                )
                Table(differences, selection: $selectedDifferenceID, sortOrder: $sortOrder) {
                    TableColumn(L10n.string("comparison.column.path"), value: \.relativePath) { difference in
                        Text(verbatim: difference.relativePath)
                            .lineLimit(1).truncationMode(.middle)
                            .help(difference.relativePath)
                    }.width(min: 160, ideal: 210)
                    TableColumn(L10n.string("comparison.column.difference")) { difference in
                        Text(differenceName(difference.kind, comparesContents: result.snapshot.compareFileContents)).lineLimit(1)
                    }.width(min: 95, ideal: 110)
                    TableColumn(L10n.string("comparison.panel.left")) { difference in
                        compactEntry(difference.left)
                    }.width(min: 100, ideal: 120)
                    TableColumn(L10n.string("comparison.panel.right")) { difference in
                        compactEntry(difference.right)
                    }.width(min: 100, ideal: 120)
                    TableColumn(L10n.string("comparison.column.action")) { difference in
                        let path = difference.relativePath
                        let canLeft = rowCopyAvailability.leftToRightPaths.contains(path) || (difference.kind == .metadataMismatch && difference.left?.type == .file && difference.right?.type == .file)
                        let canRight = rowCopyAvailability.rightToLeftPaths.contains(path) || (difference.kind == .metadataMismatch && difference.left?.type == .file && difference.right?.type == .file)
                        if canLeft || canRight {
                            Picker(L10n.string("comparison.column.action"), selection: Binding<FolderCopyDirection?>(
                                get: { rowSelections[path] }, set: { rowSelections[path] = $0 })) {
                                Text(L10n.string("comparison.rowSkip")).tag(Optional<FolderCopyDirection>.none)
                                if canLeft { Text(L10n.string("comparison.copyRow.compactRight")).tag(Optional(FolderCopyDirection.leftToRight)) }
                                if canRight { Text(L10n.string("comparison.copyRow.compactLeft")).tag(Optional(FolderCopyDirection.rightToLeft)) }
                            }
                            .pickerStyle(.menu).labelsHidden()
                            .disabled(rowCopyAvailability.selectorsDisabled)
                            .accessibilityLabel("\(path), \(L10n.string("comparison.column.action"))")
                        } else {
                            Text(L10n.string(difference.kind == .typeMismatch ? "folderCopy.skip.typeMismatch" :
                                (difference.left?.type == .directory || difference.right?.type == .directory ? "folderCopy.skip.folderNotCopied" :
                                (difference.left?.type == .symbolicLink || difference.right?.type == .symbolicLink ? "folderCopy.skip.symbolicLinkNotCopied" : "folderCopy.skip.destinationParentMissing"))))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.width(min: 110, ideal: 115)
                }
                .frame(minHeight: 100, maxHeight: .infinity)
                .secondaryContentStyle()
                if let selected = differences.first(where: { $0.id == selectedDifferenceID }),
                   let left = selected.left, let right = selected.right {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: selected.relativePath).font(.caption.weight(.semibold))
                        Text(comparisonDetails(selected, left: left, right: right, snapshot: result.snapshot))
                            .font(.caption).textSelection(.enabled)
                    }
                }
            }
            if presentation.isStale {
                HStack {
                    Text(L10n.string("comparison.stale")).foregroundStyle(.secondary)
                    Button(L10n.string("comparison.refresh"), action: onRefresh)
                }
            }
            if presentation.copyFlow == nil, !presentation.isStale, !rowSelections.isEmpty {
                Button(L10n.string("comparison.previewSelection", Int64(rowSelections.count))) { onPreviewSelection(rowSelections) }
            }
            if presentation.copyFlow == nil, !presentation.isStale,
               hasCopyableMissingFiles(result),
               FolderCopyService().canPlan(from: presentation.snapshot) {
                Button(L10n.string("folderCopy.action"), action: onBeginCopy)
                    .accessibilityHint(L10n.string("folderCopy.actionHint"))
            }
            if presentation.copyFlow == nil, !presentation.isStale,
               FolderCopyService().canPlan(from: presentation.snapshot) {
                Button(L10n.string("folderSync.action"), action: onBeginUpdate)
                    .accessibilityHint(L10n.string("folderSync.actionHint"))
                Button(L10n.string("folderMirror.action"), action: onBeginMirror)
                    .accessibilityHint(L10n.string("folderMirror.actionHint"))
            }
        }
    }

    private func comparisonDetails(_ difference: FolderComparisonDifference, left: FolderComparisonEntry, right: FolderComparisonEntry, snapshot: FolderComparisonSnapshot) -> String {
        let compareContents = snapshot.compareFileContents
        func pair(_ key: String, _ l: String, _ r: String) -> String {
            "\(L10n.string(key)): \(L10n.string("comparison.panel.left")) \(l) · \(L10n.string("comparison.panel.right")) \(r)"
        }
        func typeName(_ type: FolderComparisonItemType) -> String {
            L10n.string("comparison.type.\(type.rawValue)")
        }
        func timestamp(_ date: Date?) -> String {
            guard let date else { return L10n.string("comparison.entry.noDate") }
            let seconds = floor(date.timeIntervalSinceReferenceDate)
            let fraction = Int((date.timeIntervalSinceReferenceDate - seconds) * 1_000_000_000)
            let base = Date(timeIntervalSinceReferenceDate: seconds).formatted(date: .numeric, time: .standard)
            return base + String(format: ".%09d", fraction)
        }
        if difference.kind == .typeMismatch {
            return pair("comparison.detail.type", typeName(left.type), typeName(right.type))
        }
        if left.type == .symbolicLink {
            return pair("comparison.detail.target", left.symbolicLinkTarget ?? "—", right.symbolicLinkTarget ?? "—")
        }
        if compareContents && left.type == .file {
            return pair("comparison.detail.contents", left.contentDigest ?? "—", right.contentDigest ?? "—")
        }
        var details: [String] = []
        if left.size != right.size {
            details.append(pair("comparison.detail.size", left.size.map(String.init) ?? "—", right.size.map(String.init) ?? "—"))
        }
        if !FolderComparisonService.modificationDatesMatch(left.modified, right.modified, tolerance: snapshot.modificationTimeTolerance) {
            var value = pair("comparison.detail.modified", timestamp(left.modified), timestamp(right.modified))
            if let l = left.modified, let r = right.modified {
                value += " · " + L10n.string(l > r ? "comparison.detail.newerLeft" : "comparison.detail.newerRight")
            }
            details.append(value)
        }
        return details.joined(separator: "\n")
    }

    private func compactEntry(_ entry: FolderComparisonEntry?) -> some View {
        Text(entry.map { entry in
            if entry.type == .file {
                return entry.size.map { FileEntry.formattedSize($0) } ?? "—"
            }
            return entryDescription(entry)
        } ?? L10n.string("comparison.entry.missing"))
        .lineLimit(1).truncationMode(.middle)
        .foregroundStyle(entry == nil ? Color.secondary : Color.primary)
        .help(entry.map(entryDescription) ?? L10n.string("comparison.entry.missing"))
        .accessibilityLabel(entry.map(entryDescription) ?? L10n.string("comparison.entry.missing"))
    }

    private func rootHeader(side: FolderComparisonSide, path: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.string(side == .left ? "comparison.panel.left" : "comparison.panel.right"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: path)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .accessibilityLabel(path)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    private func handleArrowKey(_ event: NSEvent) -> Bool {
        guard presentation.copyFlow == nil,
              case .completed(let result) = presentation.status,
              !result.differences.isEmpty,
              !event.modifierFlags.contains(.command),
              !event.modifierFlags.contains(.control),
              !event.modifierFlags.contains(.option),
              !event.modifierFlags.contains(.shift) else { return false }

        let keyDirection: Int
        switch event.keyCode {
        case 125: keyDirection = 1 // Down
        case 126: keyDirection = -1 // Up
        default: return false
        }

        let differences = result.differences.sorted(using: sortOrder)
        let currentIndex = selectedDifferenceID.flatMap { id in
            differences.firstIndex(where: { $0.id == id })
        }
        let nextIndex: Int
        if keyDirection > 0 {
            nextIndex = min((currentIndex ?? -1) + 1, differences.count - 1)
        } else {
            nextIndex = max((currentIndex ?? differences.count) - 1, 0)
        }
        selectedDifferenceID = differences[nextIndex].id
        return true
    }

    private func hasCopyableMissingFiles(_ result: FolderComparisonResult) -> Bool {
        result.differences.contains { difference in
            switch difference.kind {
            case .onlyLeft: difference.left?.type == .file
            case .onlyRight: difference.right?.type == .file
            case .typeMismatch, .metadataMismatch: false
            }
        }
    }

    private func differenceName(_ kind: FolderComparisonDifferenceKind, comparesContents: Bool) -> String {
        switch kind {
        case .onlyLeft: L10n.string("comparison.kind.onlyLeft")
        case .onlyRight: L10n.string("comparison.kind.onlyRight")
        case .typeMismatch: L10n.string("comparison.kind.typeMismatch")
        case .metadataMismatch:
            // With hashed contents, a same-type file mismatch is a content difference.
            L10n.string(comparesContents ? "comparison.kind.contentMismatch" : "comparison.kind.metadataMismatch")
        }
    }

    private func entryDescription(_ entry: FolderComparisonEntry) -> String {
        switch entry.type {
        case .file:
            let size = entry.size.map { FileEntry.formattedSize($0) } ?? "—"
            let date = entry.modified?.formatted(date: .numeric, time: .shortened)
                ?? L10n.string("comparison.entry.noDate")
            return L10n.string("comparison.entry.fileDetails", L10n.string("comparison.type.file"), size, date)
        case .directory:
            return L10n.string("comparison.type.directory")
        case .symbolicLink:
            return L10n.string("comparison.entry.linkTarget", entry.symbolicLinkTarget ?? "")
        case .other:
            return L10n.string("comparison.type.other")
        }
    }

    private func progressDescription(_ progress: FolderComparisonProgress) -> String {
        L10n.string(
            "comparison.progress",
            L10n.string(progress.side == .left ? "panel.left" : "panel.right"),
            Int64(progress.scannedEntries),
            progress.currentRelativePath
        )
    }
}
private struct ComparisonKeyEventBridge: NSViewRepresentable {
    let handler: (NSEvent) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(handler: handler) }

    func makeNSView(context: Context) -> NSView {
        let view = WindowTrackingKeyEventView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.window = window
        }
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.handler = handler
        context.coordinator.window = nsView.window
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    final class Coordinator {
        var handler: (NSEvent) -> Bool
        weak var window: NSWindow?
        private var monitor: Any?

        init(handler: @escaping (NSEvent) -> Bool) {
            self.handler = handler
        }

        func install() {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                guard let window = self.window else { return event }
                guard event.window === window,
                      window.isKeyWindow,
                      NSApp.keyWindow === window,
                      NSApp.modalWindow == nil || NSApp.modalWindow === window,
                      !Self.isTextResponder(window.firstResponder) else { return event }
                return self.handler(event) ? nil : event
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            window = nil
        }

        private static func isTextResponder(_ responder: NSResponder?) -> Bool {
            guard let responder else { return false }
            return responder is NSTextView || responder is NSTextField
        }
    }
}
