import AppKit
import SwiftUI

struct FileContentComparisonSheet: View {
    let presentation: FileContentComparisonPresentation
    let onCancel: () -> Void
    let onClose: () -> Void
    @State private var selectedDifferenceIndex = 0

    private var isRunning: Bool {
        switch presentation.status {
        case .comparing, .comparingBytes, .requestingPermission: true
        case .completed, .byteComparisonCompleted, .failed, .byteComparisonFailed, .cancelled: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string(presentation.mode == .bytes ? "byteComparison.title" : "contentComparison.title"))
                .font(.title2.bold())
            headers
            Divider()
            content
            Spacer(minLength: 0)
            HStack {
                Spacer()
                if isRunning {
                    Button(L10n.string("contentComparison.cancel"), action: onCancel)
                } else {
                    Button(L10n.string("comparison.close"), action: onClose)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 900, minHeight: 560)
        .secondaryScreenStyle()
        .onExitCommand(perform: onClose)
        .onChange(of: presentation.id) { _, _ in selectedDifferenceIndex = 0 }
    }

    private var headers: some View {
        HStack(alignment: .top, spacing: 12) {
            sideHeader(
                side: .left,
                url: presentation.request.leftURL,
                encoding: completedResult?.leftEncoding
            )
            sideHeader(
                side: .right,
                url: presentation.request.rightURL,
                encoding: completedResult?.rightEncoding
            )
        }
    }

    private var completedResult: FileContentComparisonResult? {
        guard case .completed(let result) = presentation.status else { return nil }
        return result
    }

    private func sideHeader(side: FileContentComparisonSide, url: URL, encoding: FileTextEncoding?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.string(side == .left ? "contentComparison.left" : "contentComparison.right"))
                .font(.headline)
            Text(url.lastPathComponent)
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .lineLimit(1)
            Text(url.path)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            if let encoding {
                Text(L10n.string("contentComparison.encoding", encoding.localizedName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.string(
            "contentComparison.sideHeader",
            L10n.string(side == .left ? "contentComparison.left" : "contentComparison.right"),
            url.lastPathComponent,
            url.path,
            encoding?.localizedName ?? ""
        ))
    }

    @ViewBuilder
    private var content: some View {
        switch presentation.status {
        case .comparing:
            HStack(spacing: 10) {
                ProgressView()
                Text(L10n.string("contentComparison.comparing"))
            }
            .accessibilityElement(children: .combine)
        case .comparingBytes(let completedBytes, let totalBytes):
            HStack(spacing: 10) {
                if totalBytes > 0 {
                    ProgressView(value: Double(completedBytes), total: Double(totalBytes))
                        .frame(width: 180)
                    Text(L10n.string(
                        "byteComparison.progress",
                        FileEntry.formattedSize(completedBytes),
                        FileEntry.formattedSize(totalBytes)
                    ))
                } else {
                    ProgressView()
                    Text(L10n.string("byteComparison.comparing"))
                }
            }
            .accessibilityElement(children: .combine)
        case .requestingPermission(let side, let url):
            HStack(spacing: 10) {
                ProgressView()
                Text(L10n.string(
                    "contentComparison.requestingPermission",
                    L10n.string(side == .left ? "contentComparison.left" : "contentComparison.right"),
                    url.path
                ))
            }
            .textSelection(.enabled)
        case .completed(let result):
            if result.isIdentical {
                Label(L10n.string("contentComparison.identical"), systemImage: "checkmark.circle")
                    .accessibilityLabel(L10n.string("contentComparison.identical"))
            } else {
                diffRows(result)
            }
        case .byteComparisonCompleted(let result):
            let message: String = {
                switch result {
                case .equal: return L10n.string("byteComparison.equal")
                case .bytes(let offset, let left, let right):
                    return L10n.string("byteComparison.bytes", String(offset), String(format: "%02X", left), String(format: "%02X", right))
                case .endOfFile(let offset, let leftEnded):
                    return L10n.string("byteComparison.eof", String(offset), L10n.string(leftEnded ? "contentComparison.left" : "contentComparison.right"))
                }
            }()
            Label(message, systemImage: result == .equal ? "checkmark.circle" : "arrow.left.arrow.right")
                .accessibilityLabel(message)
        case .failed(let error):
            Label(error.localizedMessage, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .accessibilityLabel(error.localizedMessage)
        case .byteComparisonFailed(let error):
            Label(error.localizedMessage, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .accessibilityLabel(error.localizedMessage)
        case .cancelled:
            let message = L10n.string(presentation.mode == .bytes ? "byteComparison.cancelled" : "contentComparison.cancelled")
            Text(message)
                .accessibilityLabel(message)
        }
    }

    private func diffRows(_ result: FileContentComparisonResult) -> some View {
        let differenceRows = result.differenceRowIndices
        let currentDifferenceIndex = min(selectedDifferenceIndex, max(0, differenceRows.count - 1))

        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        selectedDifferenceIndex -= 1
                    } label: {
                        Label(
                            L10n.string("contentComparison.differenceNavigation.previous"),
                            systemImage: "chevron.up"
                        )
                    }
                    .disabled(currentDifferenceIndex == 0 || differenceRows.isEmpty)

                    Button {
                        selectedDifferenceIndex += 1
                    } label: {
                        Label(
                            L10n.string("contentComparison.differenceNavigation.next"),
                            systemImage: "chevron.down"
                        )
                    }
                    .disabled(differenceRows.isEmpty || currentDifferenceIndex >= differenceRows.count - 1)

                    Spacer()
                    Text(L10n.string(
                        "contentComparison.differenceNavigation.count",
                        String(differenceRows.isEmpty ? 0 : currentDifferenceIndex + 1),
                        String(differenceRows.count)
                    ))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.string(
                        "contentComparison.differenceNavigation.accessibility",
                        String(differenceRows.isEmpty ? 0 : currentDifferenceIndex + 1),
                        String(differenceRows.count)
                    ))
                }

                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(result.rows.enumerated()), id: \.offset) { index, row in
                            HStack(spacing: 0) {
                                lineCell(
                                    number: row.leftLineNumber,
                                    text: row.leftText,
                                    change: row.leftChange,
                                    side: .left
                                )
                                Divider()
                                lineCell(
                                    number: row.rightLineNumber,
                                    text: row.rightText,
                                    change: row.rightChange,
                                    side: .right
                                )
                            }
                            .overlay(alignment: .bottom) { Divider() }
                            .id(index)
                        }
                    }
                }
                .accessibilityLabel(L10n.string("contentComparison.diff"))
                .background(Color(nsColor: .textBackgroundColor))
            }
            .onAppear {
                guard differenceRows.indices.contains(currentDifferenceIndex) else { return }
                proxy.scrollTo(differenceRows[currentDifferenceIndex], anchor: .center)
            }
            .onChange(of: selectedDifferenceIndex) { _, index in
                guard differenceRows.indices.contains(index) else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(differenceRows[index], anchor: .center)
                }
            }
        }
    }

    private func lineCell(
        number: Int?,
        text: String?,
        change: FileContentLineChange?,
        side: FileContentComparisonSide
    ) -> some View {
        HStack(spacing: 7) {
            Text(marker(for: change))
                .frame(width: 14, alignment: .center)
                .foregroundStyle(markerColor(for: change))
                .accessibilityHidden(true)
            Text(number.map(String.init) ?? "")
                .frame(width: 48, alignment: .trailing)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text ?? " ")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(.body, design: .monospaced))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(minWidth: 400, maxWidth: .infinity, alignment: .leading)
        .background(backgroundColor(for: change))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.string(
            "contentComparison.lineAccessibility",
            L10n.string(side == .left ? "contentComparison.left" : "contentComparison.right"),
            number.map(String.init) ?? L10n.string("contentComparison.blank"),
            accessibilityChange(for: change),
            text ?? ""
        ))
    }

    private func marker(for change: FileContentLineChange?) -> String {
        switch change {
        case .unchanged, .none: " "
        case .changed: "~"
        case .deleted: "−"
        case .inserted: "+"
        }
    }

    private func markerColor(for change: FileContentLineChange?) -> Color {
        switch change {
        case .changed: .orange
        case .deleted: .red
        case .inserted: .green
        case .unchanged, .none: .secondary
        }
    }

    private func backgroundColor(for change: FileContentLineChange?) -> Color {
        switch change {
        case .changed: Color.orange.opacity(0.10)
        case .deleted: Color.red.opacity(0.10)
        case .inserted: Color.green.opacity(0.10)
        case .unchanged, .none: .clear
        }
    }

    private func accessibilityChange(for change: FileContentLineChange?) -> String {
        switch change {
        case .unchanged: L10n.string("contentComparison.change.unchanged")
        case .changed: L10n.string("contentComparison.change.changed")
        case .deleted: L10n.string("contentComparison.change.deleted")
        case .inserted: L10n.string("contentComparison.change.inserted")
        case .none: L10n.string("contentComparison.blank")
        }
    }
}
