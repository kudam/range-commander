import SwiftUI

struct ReplacedOriginalsPresentation: Identifiable {
    let id = UUID()
    let originals: [ReplacedOriginal]
}

extension AppModel {
    /// Looks once, at the start, for originals of an unfinished Replace that did not get to the Trash (#286).
    func findReplacedOriginals() {
        let directory = replacedOriginalsDirectory
        Task { @MainActor [weak self] in
            let originals = await ReplacedOriginals.scan(directory: directory)
            guard let self, !originals.isEmpty else { return }
            waitingReplacedOriginals = ReplacedOriginalsPresentation(originals: originals)
            offerReplacedOriginals()
        }
    }

    /// Only one sheet can be open, and the question about a mirror goes first.
    var canOfferReplacedOriginals: Bool {
        waitingReplacedOriginals != nil && !isExternalOpenHeldBySheet
            && !isCheckingMirrorRecovery && !isRollingBackMirrorRecovery
    }

    func offerReplacedOriginals() {
        guard canOfferReplacedOriginals else { return }
        replacedOriginalsPresentation = waitingReplacedOriginals
        waitingReplacedOriginals = nil
    }

    /// The records stay, so the next start shows them again.
    func deferReplacedOriginals() { replacedOriginalsPresentation = nil }

    /// Deletes only the records. The originals stay where they are.
    func forgetReplacedOriginals() {
        guard let presentation = replacedOriginalsPresentation else { return }
        replacedOriginalsPresentation = nil
        do { try ReplacedOriginals.forget(presentation.originals) } catch {
            presentError(error.localizedDescription)
        }
    }
}

/// A separate modifier, so that the main window does not depend on this state.
struct ReplacedOriginalsSheetModifier: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.replacedOriginalsPresentation) { presentation in
                ReplacedOriginalsSheet(originals: presentation.originals, onReveal: { model.fileRevealer($0) },
                                       onForget: model.forgetReplacedOriginals, onLater: model.deferReplacedOriginals)
            }
            .onChange(of: model.canOfferReplacedOriginals) { _, canOffer in
                if canOffer { model.offerReplacedOriginals() }
            }
    }
}

struct ReplacedOriginalsSheet: View {
    let originals: [ReplacedOriginal]
    let onReveal: (URL) -> Void
    let onForget: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("replacedOriginals.title")).font(.headline)
            Text(L10n.string("replacedOriginals.message")).fixedSize(horizontal: false, vertical: true)
            List(originals) { ReplacedOriginalRow(original: $0, onReveal: onReveal) }
                .frame(height: originals.count > 2 ? 280 : 150)
            Text(L10n.string("replacedOriginals.forgetExplanation"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L10n.string("replacedOriginals.forget"), action: onForget)
                Spacer()
                Button(L10n.string("folderMirror.recoveryLater"), action: onLater).keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 580)
    }
}

private struct ReplacedOriginalRow: View {
    let original: ReplacedOriginal
    let onReveal: (URL) -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(original.name)
                Text(original.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Button(L10n.string("context.showInFinder")) { onReveal(original.url) }
        }
        .padding(.vertical, 2)
    }
}
