import AppKit
import Darwin
import Foundation
@preconcurrency import Quartz
import SwiftUI

/// What the Quick View panel displays for the active panel's current selection (#227).
enum QuickViewItem: Equatable, Sendable {
    case empty
    case unsupportedLocation
    case folder(URL)
    case file(URL)
    /// A regular file with no content, shown with the F3 viewer's empty message (#245).
    case emptyFile(URL)
}

struct QuickViewFolderCountLimits: Equatable, Sendable {
    var maxEntries: Int = 10_000
    var maxDuration: TimeInterval = 0.5

    static let `default` = QuickViewFolderCountLimits()
}

enum QuickViewFolderCount: Equatable, Sendable {
    case loading
    case exact(Int)
    case atLeast(Int)
    case timedOut
    case unavailable
}

enum QuickViewFolderCounter {
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    static func count(
        in directory: URL,
        limits: QuickViewFolderCountLimits = .default
    ) async -> QuickViewFolderCount {
        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            do {
                let result = try await BoundedFileSystemWork.directories(for: directory).run(
                    timeout: limits.maxDuration + 0.15
                ) {
                    countSynchronously(in: directory, limits: limits, shouldCancel: { flag.isCancelled })
                }
                return result ?? .timedOut
            } catch is CancellationError {
                return .loading
            } catch {
                return .timedOut
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// Runs synchronously on a background queue; reads direct directory names only,
    /// without following symlinks outside the folder or descending into children.
    static func countSynchronously(
        in directory: URL,
        limits: QuickViewFolderCountLimits = .default,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        shouldCancel: () -> Bool = { false }
    ) -> QuickViewFolderCount? {
        guard directory.isFileURL else { return .unavailable }
        let fd: Int32 = directory.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return .unavailable }
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return .unavailable
        }
        defer { closedir(dir) }

        let deadline = now() + limits.maxDuration
        var count = 0
        while let entry = readdir(dir) {
            if shouldCancel() { return nil }
            if now() >= deadline { return .timedOut }
            let length = entry.pointee.d_namlen
            if (length == 1 && entry.pointee.d_name.0 == 0x2E) ||
               (length == 2 && entry.pointee.d_name.0 == 0x2E && entry.pointee.d_name.1 == 0x2E) {
                continue
            }
            if count >= limits.maxEntries {
                return .atLeast(limits.maxEntries)
            }
            count += 1
        }
        return shouldCancel() ? nil : .exact(count)
    }
}

/// Replaces the inactive panel's content with a live preview of the active panel's cursor item (#227).
struct QuickViewPanel: View {
    let model: AppModel
    let onActivate: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let item = model.quickViewItem
        let itemName: String? = switch item {
        case .file(let url), .folder(let url), .emptyFile(let url):
            url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        case .empty, .unsupportedLocation:
            nil
        }

        VStack(spacing: 0) {
            QuickViewHeader(itemName: itemName)
            Divider()
            QuickViewContent(item: item, onActivate: onActivate)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            GlassPalette.pane(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    GlassPalette.hairline(for: colorScheme, contrast: contrast),
                    lineWidth: contrast == .increased ? 1 : 0.7
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onActivate)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("quickView.accessibilityLabel"))
        .accessibilityIdentifier("quickViewPanel")
    }
}

private struct QuickViewHeader: View {
    let itemName: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye")
                .foregroundStyle(.secondary)
            Text(L10n.string("quickView.action"))
                .font(.system(size: 12, weight: .medium))
            if let itemName {
                Text("·")
                    .foregroundStyle(.secondary)
                Text(itemName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

private struct QuickViewContent: View {
    let item: QuickViewItem
    let onActivate: () -> Void

    var body: some View {
        switch item {
        case .file(let url):
            QuickLookFilePreview(url: url, onActivate: onActivate)
        case .folder(let url):
            QuickViewFolderPreview(url: url)
        case .emptyFile:
            QuickViewPlaceholder(systemImage: "doc", title: L10n.string("viewer.empty"))
        case .empty:
            QuickViewPlaceholder(
                systemImage: "eye",
                title: L10n.string("quickView.empty.title"),
                message: L10n.string("quickView.empty.message")
            )
        case .unsupportedLocation:
            QuickViewPlaceholder(
                systemImage: "externaldrive.badge.xmark",
                title: L10n.string("quickView.unsupported.title"),
                message: L10n.string("quickView.unsupported.message")
            )
        }
    }
}

private struct QuickLookFilePreview: View {
    let url: URL
    let onActivate: () -> Void
    @State private var debouncedURL: URL?

    var body: some View {
        QuickLookPreviewRepresentable(url: debouncedURL, onActivate: onActivate)
            .task(id: url) {
                do {
                    try await Task.sleep(for: .milliseconds(175))
                } catch {
                    return
                }
                debouncedURL = url
            }
    }
}

private struct QuickLookPreviewRepresentable: NSViewRepresentable {
    let url: URL?
    let onActivate: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> QuickLookPreviewContainerView {
        let container = QuickLookPreviewContainerView()
        container.onActivate = onActivate
        return container
    }

    func updateNSView(_ container: QuickLookPreviewContainerView, context: Context) {
        container.onActivate = onActivate
        if context.coordinator.appliedURL != url {
            context.coordinator.appliedURL = url
            container.previewView.previewItem = url.map { $0 as NSURL }
        }
    }

    static func dismantleNSView(_ container: QuickLookPreviewContainerView, coordinator: Coordinator) {
        coordinator.appliedURL = nil
        container.onActivate = nil
        container.previewView.previewItem = nil
        container.previewView.close()
    }

    @MainActor
    final class Coordinator {
        var appliedURL: URL?
    }
}

private final class QuickLookPreviewContainerView: NSView {
    let previewView: QLPreviewView
    var onActivate: (() -> Void)?

    override init(frame frameRect: NSRect) {
        previewView = QLPreviewView(frame: frameRect, style: .normal) ?? QLPreviewView(frame: frameRect)
        super.init(frame: frameRect)
        previewView.autostarts = false
        previewView.shouldCloseWithWindow = false
        previewView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(previewView)
        NSLayoutConstraint.activate([
            previewView.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewView.topAnchor.constraint(equalTo: topAnchor),
            previewView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        click.delaysPrimaryMouseButtonEvents = false
        addGestureRecognizer(click)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleClick() {
        onActivate?()
    }
}

private struct QuickViewFolderPreview: View {
    let url: URL
    @State private var countState: QuickViewFolderCount = .loading

    var body: some View {
        let folderName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        VStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(folderName)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
            Text(countText)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            countState = .loading
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            let result = await QuickViewFolderCounter.count(in: url)
            guard !Task.isCancelled else { return }
            countState = result
        }
    }

    private var countText: String {
        switch countState {
        case .loading, .timedOut, .unavailable:
            L10n.string("quickView.folder.unknown")
        case .exact(let count):
            L10n.string("status.items", count)
        case .atLeast(let limit):
            L10n.string("quickView.folder.atLeast", limit.formatted())
        }
    }
}

private struct QuickViewPlaceholder: View {
    let systemImage: String
    let title: String
    var message: String? = nil

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
