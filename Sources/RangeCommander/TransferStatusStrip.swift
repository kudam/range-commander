import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TransferStatusStrip: View {
    let model: AppModel
    @Binding var isExpanded: Bool
    let maxHeight: CGFloat
    let openTerminal: () -> Void
    @State private var contentHeight: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var transferCount: Int { model.transferActivityCount }

    private var hasActivity: Bool {
        transferCount > 0 || model.isFileOperationQueuePaused
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right")
                        .foregroundStyle(.secondary)
                    Text(L10n.string("transfers.title"))
                        .fontWeight(.medium)
                    if transferCount > 0 {
                        Text(L10n.string("transfers.count", Int64(transferCount)))
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else if let result = model.collapsedTransferResult {
                        // The last Test Archive result stays visible without expanding (#243).
                        Image(systemName: result.iconName)
                            .foregroundStyle(result.outcome == .failed ? .red : (result.outcome == .cancelled ? .secondary : .green))
                            .accessibilityLabel(result.outcome.accessibilityLabel)
                        Text(result.singleLineSummary)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(result.detail)
                    } else if !model.isFileOperationQueuePaused {
                        Text(L10n.string("transfers.idle"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if hasActivity && !isExpanded {
                        if let operation = model.mutationState {
                            Text(operation.progress.kind.title)
                            .help(model.activeQueuedFileOperation?.remoteCopy != nil ? L10n.string("remote.transfer.label") : operation.progress.kind.title).lineLimit(1)
                            if let fraction = operation.progress.fraction {
                                ProgressView(value: fraction).frame(width: 100)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(L10n.string(isExpanded ? "transfers.collapse" : "transfers.expand"))
            Button(L10n.string("terminal.title"), action: openTerminal).buttonStyle(.borderless)
            }

            if isExpanded {
                ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                if !hasActivity && model.completedTransfers.isEmpty {
                    Text(L10n.string("transfers.empty.message"))
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                }
                if !model.completedTransfers.isEmpty {
                    VStack(spacing: 8) {
                            ForEach(model.completedTransfers) { transfer in
                                HStack(spacing: 8) {
                                    Image(systemName: transfer.iconName)
                                        .accessibilityLabel(transfer.outcome.accessibilityLabel)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(transfer.title)
                                            Text(transfer.completedAt, format: .dateTime.hour().minute().second())
                                                .foregroundStyle(.secondary)
                                        }
                                        if let summary = transfer.copySummary { Text(summary) }
                                        Text(transfer.compactDetail ?? transfer.detail).foregroundStyle(.secondary)
                                            .lineLimit(transfer.retainUntilDismissed ? nil : 2).textSelection(.enabled)
                                            .help(transfer.detail)
                                        if let quarantine = transfer.mirrorQuarantine {
                                            Text(L10n.string("folderMirror.quarantineKept", quarantine.url.path))
                                                .foregroundStyle(.secondary).textSelection(.enabled)
                                        }
                                        if transfer.retryParentTransferID != nil {
                                            Text(L10n.string("transfers.retryAttempt"))
                                                .font(.system(size: 10)).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(transfer.detail, forType: .string)
                                    } label: { Image(systemName: "doc.on.doc") }
                                        .buttonStyle(.borderless)
                                        .help(L10n.string("transfers.copyPaths"))
                                        .accessibilityLabel(L10n.string("transfers.copyPaths"))
                                    TransferUndoButton(model: model, history: model.history, transfer: transfer)
                                    if transfer.mirrorQuarantine != nil {
                                        Button { model.showMirrorQuarantineInFinder(transferID: transfer.id) } label: {
                                            Image(systemName: "folder")
                                        }
                                        .buttonStyle(.borderless)
                                        .help(L10n.string("context.showInFinder"))
                                        .accessibilityLabel(L10n.string("context.showInFinder"))
                                        Button { model.trashMirrorQuarantine(transferID: transfer.id) } label: {
                                            Image(systemName: "trash")
                                        }
                                        .disabled(model.isMutationBusy)
                                        .buttonStyle(.borderless)
                                        .help(L10n.string("folderMirror.quarantineTrash"))
                                        .accessibilityLabel(L10n.string("folderMirror.quarantineTrash"))
                                    }
                                    if transfer.retryIntent != nil {
                                        Button { model.retryFailedTransfer(transfer.id) } label: {
                                            Image(systemName: "arrow.clockwise")
                                        }
                                        .disabled(!model.canRetryTransfer(transfer))
                                        .buttonStyle(.borderless)
                                        .help(L10n.string("transfers.retry"))
                                        .accessibilityLabel(L10n.string("transfers.retry"))
                                    }
                                    Button { model.removeCompletedTransfer(transfer.id) } label: { Image(systemName: "xmark.circle") }
                                        .buttonStyle(.borderless)
                                        .help(L10n.string("transfers.removeHistory"))
                                        .accessibilityLabel(L10n.string("transfers.removeHistory"))
                                }.font(.system(size: 12))
                            }
                    }
                }
                if let operation = model.mutationState {
                    HStack(spacing: 8) {
                        // Decorative: the kind's name follows.
                        Image(systemName: operation.progress.kind.iconName).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(operation.progress.kind.title)
                        if let fraction = operation.progress.fraction {
                            ProgressView(value: fraction).progressViewStyle(.linear).frame(maxWidth: 180)
                        } else {
                            ProgressView().progressViewStyle(.linear).frame(maxWidth: 180)
                        }
                        Text(operation.progress.total.map { "\(operation.progress.completed)/\($0)" } ?? "\(operation.progress.completed)")
                            .monospacedDigit().foregroundStyle(.secondary)
                        if let copied = operation.progress.completedBytes, let total = operation.progress.totalBytes {
                            Text("\(FileEntry.formattedSize(copied)) / \(FileEntry.formattedSize(total))")
                                .monospacedDigit().foregroundStyle(.secondary)
                            if let fraction = operation.progress.fraction {
                                Text("\(Int(fraction * 100))%")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            if let rate = operation.progress.bytesPerSecond, rate > 0 {
                                Text(L10n.string("transfers.speed", FileEntry.formattedSize(Int64(rate))))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 4)
                        if let pause = model.transferPausePhase {
                            if pause != .running {
                                Text(L10n.string(pause == .paused ? "transfers.paused" : "transfers.pausing"))
                                    .foregroundStyle(.secondary)
                            }
                            Button(L10n.string(pause == .running ? "transfers.pause" : "transfers.resume")) {
                                model.toggleTransferPause()
                            }
                            .help(L10n.string("transfers.pauseHelp"))
                            .controlSize(.small)
                        }
                        Button(operation.isCancelling ? L10n.string("status.cancelling") : L10n.string("dialog.cancel")) {
                            model.cancelTransfer(.mutation)
                        }
                        .disabled(!model.canCancelTransfer(.mutation))
                        .controlSize(.small)
                    }
                    .font(.system(size: 12))
                }
                if model.isPreparingPermanentDelete {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string("delete.permanent.preparing"))
                        Spacer(minLength: 4)
                        Button(L10n.string("dialog.cancel")) { model.cancelTransfer(.permanentDeletePreparation) }
                            .disabled(!model.canCancelTransfer(.permanentDeletePreparation))
                            .controlSize(.small)
                    }
                    .font(.system(size: 12))
                }
                if let progress = model.permanentDeleteProgress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string("delete.permanent.running", Int64(progress.completed), Int64(progress.total)))
                            .monospacedDigit()
                        Spacer(minLength: 4)
                        Button(L10n.string(progress.isCancelling ? "status.cancelling" : "dialog.cancel")) {
                            model.cancelTransfer(.permanentDelete)
                        }
                        .disabled(!model.canCancelTransfer(.permanentDelete))
                        .controlSize(.small)
                    }
                    .font(.system(size: 12))
                }
                if model.isFileOperationQueuePaused, !model.queuedFileOperations.isEmpty {
                    HStack(spacing: 8) {
                        Text(L10n.string("status.queuePaused", Int64(model.queuedFileOperations.count)))
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.string("action.queueContinue")) { model.continueFileOperationQueue() }
                            .controlSize(.small)
                        Button(L10n.string("action.queueDiscard"), role: .destructive) { model.discardFileOperationQueue() }
                            .controlSize(.small)
                    }
                }
                if model.isFTPDownloadBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string(model.active.isSFTPRemote ? "sftp.downloading" : "ftp.downloading"))
                        Spacer()
                        Button(L10n.string("dialog.cancel")) { model.cancelTransfer(.ftpDownload) }
                            .disabled(!model.canCancelTransfer(.ftpDownload))
                            .controlSize(.small)
                    }
                    .font(.system(size: 12))
                }
                if !model.queuedFileOperations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.string("transfers.waiting"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        ForEach(Array(model.queuedFileOperations.enumerated()), id: \.element.id) { item in
                            let index = item.offset
                            let request = item.element
                            HStack(spacing: 6) {
                                Image(systemName: request.kind == .copy ? "doc.on.doc" : "arrow.right")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(request.kind.title).fontWeight(.medium)
                                    Text("\(request.sources.map(\.lastPathComponent).joined(separator: ", ")) → \(request.targetDirectory.lastPathComponent)")
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 2)
                                Button {
                                    model.moveQueuedFileOperation(id: request.id, to: index - 1)
                                } label: {
                                    Image(systemName: "arrow.up")
                                }
                                .disabled(index == 0)
                                .help(L10n.string("transfers.moveEarlier"))
                                .accessibilityLabel(L10n.string("transfers.moveEarlier"))
                                .buttonStyle(.borderless)
                                Button {
                                    model.moveQueuedFileOperation(id: request.id, to: index + 1)
                                } label: {
                                    Image(systemName: "arrow.down")
                                }
                                .disabled(index == model.queuedFileOperations.count - 1)
                                .help(L10n.string("transfers.moveLater"))
                                .accessibilityLabel(L10n.string("transfers.moveLater"))
                                .buttonStyle(.borderless)
                                Button {
                                    model.cancelQueuedFileOperation(id: request.id)
                                } label: {
                                    Image(systemName: "xmark.circle")
                                }
                                .help(L10n.string("transfers.cancelQueued"))
                                .accessibilityLabel(L10n.string("transfers.cancelQueued"))
                                .buttonStyle(.borderless)
                            }
                            .font(.system(size: 11))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(contentHeight, max(0, maxHeight - 36)))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(GlassPalette.chrome(for: colorScheme).opacity(0.42))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(GlassPalette.hairline(for: colorScheme, contrast: contrast), lineWidth: 0.65)
                .allowsHitTesting(false)
        }

    }
}

private struct TransferUndoButton: View {
    let model: AppModel
    @ObservedObject var history: OperationHistory
    let transfer: CompletedTransfer

    var body: some View {
        if let originTransferID = transfer.originTransferID, transfer.canUndo(in: history) {
            Button(L10n.string("action.undo.short")) {
                guard AppShortcuts.shared.canInvoke(.undo) else { return }
                model.undo(originTransferID: originTransferID)
            }
                .disabled(!history.canUndo || model.isMutationBusy || !AppShortcuts.shared.canInvoke(.undo))
                .buttonStyle(.borderless)
        }
    }
}

/// Installs the custom, titleless control row as a native titlebar accessory.
/// Its leading edge is derived from the traffic-light controls, so it does not
/// span or intercept their hit area.
