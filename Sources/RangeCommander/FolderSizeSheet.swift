import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderSizeSheet: View {
    let presentation: FolderSizePresentation
    let onCancel: () -> Void
    let onClose: () -> Void

    private var progress: FolderSizeProgress { presentation.progress }

    private var statusText: String {
        switch presentation.status {
        case .scanning: L10n.string("folderSize.status.scanning")
        case .completed: L10n.string("folderSize.status.completed")
        case .partial: L10n.string("folderSize.status.partial")
        case .cancelled: L10n.string("folderSize.status.cancelled")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L10n.string("folderSize.title"))
                .font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.string("folderSize.directory"))
                    .font(.headline)
                Text(presentation.directory.lastPathComponent.isEmpty ? presentation.directory.path : presentation.directory.lastPathComponent)
                    .font(.headline)
                    .textSelection(.enabled)
                Text(presentation.directory.path)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(3)
            }
        Label(statusText, systemImage: presentation.status == .completed ? "checkmark.circle" :
                    (presentation.status == .partial ? "exclamationmark.triangle" :
                        (presentation.status == .cancelled ? "xmark.circle" : "arrow.triangle.2.circlepath")))
                .font(.headline)

            if presentation.status == .scanning {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel(L10n.string("folderSize.status.scanning"))
            }

            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 10) {
                GridRow {
                    Text(L10n.string("folderSize.logicalSize"))
                    Text(FileEntry.formattedSize(Int64(clamping: progress.logicalBytes)))
                        .monospacedDigit()
                }
                GridRow {
                    Text(L10n.string("folderSize.files"))
                    Text(progress.files.formatted()).monospacedDigit()
                }
                GridRow {
                    Text(L10n.string("folderSize.directories"))
                    Text(progress.directories.formatted()).monospacedDigit()
                }
                GridRow {
                    Text(L10n.string("folderSize.scannedItems"))
                    Text(progress.scannedItems.formatted()).monospacedDigit()
                }
                if progress.skippedItems > 0 {
                    GridRow {
                        Text(L10n.string("folderSize.skippedItems"))
                        Text(progress.skippedItems.formatted()).monospacedDigit()
                    }
                }
            }

            if let path = progress.representativeErrorPath {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.string("folderSize.firstErrorPath"))
                        .font(.subheadline.weight(.medium))
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                .foregroundStyle(.secondary)
            }

            Text(L10n.string("folderSize.logicalSize.help"))
                .font(.footnote)
                .foregroundStyle(.secondary)

            HStack {
                Button(L10n.string("context.copyPath")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(presentation.directory.path, forType: .string)
                }
                Spacer()
                if presentation.status == .scanning {
                    Button(L10n.string("dialog.cancel"), action: onCancel)
                }
                Button(L10n.string("dialog.close"), action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 680, minHeight: 360)
    }
}
