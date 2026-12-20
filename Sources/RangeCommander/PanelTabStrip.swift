import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct SelectedTabOutline: Shape {
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = min(9, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.maxY))
        path.addLine(to: CGPoint(x: 0, y: radius))
        path.addQuadCurve(to: CGPoint(x: radius, y: 0), control: .zero)
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: 0))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: radius), control: CGPoint(x: rect.maxX, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

struct PanelTabStrip: View {
    let panelID: PanelID
    let tabs: [PanelModel]
    let activeTab: PanelModel
    let isActivePane: Bool
    let isFTPDownloadBusy: (PanelModel) -> Bool
    let onSelect: (PanelModel) -> Void
    let onNew: () -> Void
    let onClose: (PanelModel) -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    var acceptsDrops: (PanelID) -> Bool = { _ in true }
    let onExternalDrop: (ExternalFileDropRequest) -> Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var dropTargetTabID: UUID?

    var body: some View {
        HStack(spacing: 3) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(tabs, id: \.id) { tab in
                            let selected = tab.id == activeTab.id
                            let tabContent = HStack(spacing: 2) {
                                Button { onSelect(tab) } label: {
                                    Text(tab.tabTitle)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: 150, alignment: .leading)
                                        .padding(.leading, 7)
                                        .padding(.vertical, 5)
                                        .font(.system(size: 15, weight: .regular))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.string("tabs.tabLabel", panelID.title, tab.tabTitle))
                                .accessibilityValue(L10n.string(selected ? "tabs.active" : "tabs.inactive"))
                                .accessibilityAddTraits(selected ? .isSelected : [])

                                Button { onClose(tab) } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .frame(width: 22, height: 28)
                                }
                                .buttonStyle(.borderless)
                                .help(L10n.string("tabs.close", tab.tabTitle))
                                .accessibilityLabel(L10n.string("tabs.close", tab.tabTitle))
                                .disabled((tab.isFTPRemote || tab.isSFTPRemote) && isFTPDownloadBusy(tab))
                            }
                            .padding(.horizontal, 0)
                            .padding(.vertical, 0)
                            .background {
                                UnevenRoundedRectangle(
                                    cornerRadii: RectangleCornerRadii(
                                        topLeading: 9, bottomLeading: 0,
                                        bottomTrailing: 0, topTrailing: 9
                                    ),
                                    style: .continuous
                                )
                                .fill(selected ? GlassPalette.pane(for: colorScheme) : GlassPalette.chrome(for: colorScheme).opacity(colorScheme == .dark ? 0.34 : 0.30))
                                .overlay {
                                    UnevenRoundedRectangle(
                                        cornerRadii: RectangleCornerRadii(
                                            topLeading: 9, bottomLeading: 0,
                                            bottomTrailing: 0, topTrailing: 9
                                        ), style: .continuous
                                    )
                                    .fill(Color.accentColor.opacity(selected && isActivePane ? (colorScheme == .dark ? 0.28 : 0.16) : 0))
                                }
                                .overlay {
                                    if selected && isActivePane {
                                        SelectedTabOutline()
                                            .stroke(GlassPalette.activeOutline(for: colorScheme, contrast: contrast),
                                                    lineWidth: GlassPalette.activeTabOutlineWidth(
                                                        contrast: contrast, differentiateWithoutColor: differentiateWithoutColor))
                                            .allowsHitTesting(false)
                                    } else if !selected {
                                        UnevenRoundedRectangle(
                                            cornerRadii: RectangleCornerRadii(
                                                topLeading: 9, bottomLeading: 0,
                                                bottomTrailing: 0, topTrailing: 9
                                            ),
                                            style: .continuous
                                        )
                                        .strokeBorder(GlassPalette.hairline(for: colorScheme, contrast: contrast), lineWidth: 0.65)
                                    }
                                }
                            }
                            .overlay {
                                if dropTargetTabID == tab.id {
                                    UnevenRoundedRectangle(
                                        cornerRadii: RectangleCornerRadii(
                                            topLeading: 9, bottomLeading: 0,
                                            bottomTrailing: 0, topTrailing: 9
                                        ),
                                        style: .continuous
                                    )
                                    .stroke(GlassPalette.activeOutline(for: colorScheme), lineWidth: 2)
                                    .allowsHitTesting(false)
                                }
                            }

                            PanelTabDropHostingBridge(
                                content: AnyView(tabContent),
                                endpoint: FileTableDropEndpoint(
                                    panelID: panelID,
                                    tabID: tab.id,
                                    directory: tab.directory,
                                    capability: FileExportCapability.resolve(
                                        isRemoteReadOnly: tab.isRemoteReadOnly,
                                        isMountedSMB: tab.smbLocation != nil,
                                        isBrowsingArchive: tab.isBrowsingArchive
                                    )
                                ),
                                acceptsDrops: acceptsDrops,
                                onExternalDrop: onExternalDrop,
                                onHover: { isTargeted in
                                    if isTargeted {
                                        dropTargetTabID = tab.id
                                    } else if dropTargetTabID == tab.id {
                                        dropTargetTabID = nil
                                    }
                                }
                            )
                            .fixedSize()
                            .overlay {
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: ActiveTabBoundsPreferenceKey.self,
                                        value: selected ? proxy.frame(in: .named("panelTabStrip")) : .zero
                                    )
                                }
                                .allowsHitTesting(false)
                            }
                        }
                    }
                    .frame(height: 30, alignment: .bottom)
                }

                Button(action: onPrevious) { Image(systemName: "chevron.backward") }
                    .buttonStyle(.borderless)
                    .help(L10n.string("tabs.previous"))
                    .accessibilityLabel(L10n.string("tabs.previous"))
                    .disabled(tabs.count < 2)
                Button(action: onNext) { Image(systemName: "chevron.forward") }
                    .buttonStyle(.borderless)
                    .help(L10n.string("tabs.next"))
                    .accessibilityLabel(L10n.string("tabs.next"))
                    .disabled(tabs.count < 2)
                Button(action: onNew) { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help(L10n.string("tabs.new"))
                    .accessibilityLabel(L10n.string("tabs.new"))
            }
        .controlSize(.small)
        .padding(.horizontal, 0)
        .frame(height: 30)
        .coordinateSpace(name: "panelTabStrip")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("tabs.panelLabel", panelID.title))
    }
}

extension PanelModel {
    /// The title of the panel's tab: the innermost open archive, the server or the folder.
    var tabTitle: String {
        if let archiveName = currentArchiveDisplayName { return archiveName }
        if isRemoteReadOnly { return remoteLabel ?? L10n.string("remote.location") }
        let root = PanelPathRoot.local(for: directory.path)
        if directory.standardizedFileURL.path == root.path { return root.title }
        return directory.lastPathComponent.isEmpty ? "/" : directory.lastPathComponent
    }
}

/// Keeps the existing SwiftUI tab buttons as the hosted content while AppKit
/// supplies a native file-URL drop destination on the complete tab surface.
private struct PanelTabDropHostingBridge: NSViewRepresentable {
    let content: AnyView
    let endpoint: FileTableDropEndpoint
    let acceptsDrops: (PanelID) -> Bool
    let onExternalDrop: (ExternalFileDropRequest) -> Bool
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> PanelTabDropHostingView {
        let view = PanelTabDropHostingView(rootView: content)
        view.update(endpoint: endpoint, acceptsDrops: acceptsDrops, onExternalDrop: onExternalDrop, onHover: onHover)
        return view
    }

    func updateNSView(_ nsView: PanelTabDropHostingView, context: Context) {
        nsView.rootView = content
        nsView.update(endpoint: endpoint, acceptsDrops: acceptsDrops, onExternalDrop: onExternalDrop, onHover: onHover)
    }
}

@MainActor
final class PanelTabDropHostingView: NSHostingView<AnyView> {
    private var endpoint: FileTableDropEndpoint!
    var acceptsDrops: (PanelID) -> Bool = { _ in true }
    private var onExternalDrop: ((ExternalFileDropRequest) -> Bool)!
    private var onHover: ((Bool) -> Void)!
    /// The file-system check of the drag over this tab, so that moving the pointer does not repeat it.
    /// One entry for one drag session, endpoint and set of items; a drop checks again.
    private var dropValidation: (key: DropValidationKey, request: ExternalFileDropRequest?)?
    private struct DropValidationKey: Equatable {
        let session: Int
        let endpoint: FileTableDropEndpoint
        let urls: [URL]
    }
    /// The file-system check of a drag. Tests replace it to count how often it runs.
    var dropValidator: ([URL], FileTableDropEndpoint, URL) -> ExternalFileDropRequest? = {
        ExternalFileDropPlanner.makeRequest(urls: $0, target: $1, targetDirectory: $2)
    }
    /// The modifier keys held now. They can change during a drag without a new check.
    var dropModifiers: () -> FileDropModifiers = {
        FileDropModifiers(command: NSEvent.modifierFlags.contains(.command),
                          option: NSEvent.modifierFlags.contains(.option))
    }

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        registerForDraggedTypes(
            [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType(rawValue: $0) }
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(
        endpoint: FileTableDropEndpoint,
        acceptsDrops: ((PanelID) -> Bool)? = nil,
        onExternalDrop: @escaping (ExternalFileDropRequest) -> Bool,
        onHover: @escaping (Bool) -> Void
    ) {
        if self.endpoint != endpoint { dropValidation = nil }
        self.endpoint = endpoint
        if let acceptsDrops { self.acceptsDrops = acceptsDrops }
        self.onExternalDrop = onExternalDrop
        self.onHover = onHover
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard validatedRequest(from: sender, reusesValidation: true) != nil else {
            onHover?(false)
            return []
        }
        onHover?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard validatedRequest(from: sender, reusesValidation: true) != nil else {
            onHover?(false)
            return []
        }
        onHover?(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropValidation = nil
        onHover?(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        validatedRequest(from: sender, reusesValidation: true) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { onHover?(false) }
        guard let request = validatedRequest(from: sender, reusesValidation: false) else { return false }
        return onExternalDrop?(request) ?? false
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        dropValidation = nil
        onHover?(false)
    }

    /// The same checks, in the same order, as `ExternalFileDropPlanner.makeRequest(from:...)`.
    /// The cheap ones run every time; only the file-system check is reused within one drag session.
    private func validatedRequest(from info: any NSDraggingInfo, reusesValidation: Bool) -> ExternalFileDropRequest? {
        if !reusesValidation { dropValidation = nil }
        guard let endpoint, acceptsDrops(endpoint.panelID) else { return nil }
        guard !dropModifiers().command,
              endpoint.capability == .localFilesystem,
              info.draggingSourceOperationMask.contains(.copy),
              let urls = ExternalFileDropPlanner.sourceURLs(from: info.draggingPasteboard) else { return nil }
        let key = DropValidationKey(session: info.draggingSequenceNumber, endpoint: endpoint, urls: urls)
        if reusesValidation, let dropValidation, dropValidation.key == key { return dropValidation.request }
        let request = dropValidator(urls, endpoint, endpoint.directory)
        if reusesValidation { dropValidation = (key, request) }
        return request
    }
}

/// Secondary screens share the V16 neutral chrome and readable content surface.
/// Native fields and buttons retain their platform interaction and accessibility.
