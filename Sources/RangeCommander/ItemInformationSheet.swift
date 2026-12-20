import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ItemInformationSheet: View {
    let presentation: ItemInformationPresentation
    let onClose: () -> Void
    var onEditPermissions: (() -> PermissionEditorModel?)? = nil
    @State private var permissionEditor: PermissionEditorModel?
    @State private var refreshedInformation: ItemInformation?
    @State private var permissionsNeedRefresh = false

    private var unavailableText: String { L10n.string("itemInformation.unavailable") }

    private func dateText(_ date: Date?) -> String {
        date?.formatted(date: .long, time: .shortened) ?? unavailableText
    }

    private func kindText(_ information: ItemInformation) -> String {
        switch information.kind {
        case .file:
            return FileEntry.kind(forExtension: URL(fileURLWithPath: information.path).pathExtension)
        case .folder: return L10n.string("file.directory")
        case .symbolicLink: return L10n.string("file.link")
        case .other: return FileEntry.kind(forExtension: URL(fileURLWithPath: information.path).pathExtension)
        }
    }

    private func permissionsText(_ information: ItemInformation) -> String {
        guard !permissionsNeedRefresh, let mode = information.mode else { return unavailableText }
        let bits: [UInt16] = [0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001]
        let letters = Array("rwxrwxrwx")
        var characters = bits.enumerated().map { mode & $0.element != 0 ? letters[$0.offset] : "-" }
        for (index, special) in [(2, UInt16(0o4000)), (5, UInt16(0o2000)), (8, UInt16(0o1000))] where mode & special != 0 {
            let execute = characters[index] == "x"
            characters[index] = index == 8 ? (execute ? "t" : "T") : (execute ? "s" : "S")
        }
        let symbolic = String(characters)
        return "\(information.owner ?? unavailableText) / \(information.group ?? unavailableText), \(symbolic) (\(String(format: "%03o", Int(mode))))"
    }

    var body: some View {
        if let permissionEditor {
            PermissionEditorSheet(editor: permissionEditor) {
                let successful = permissionEditor.shouldCloseAfterSuccess
                self.permissionEditor = nil
                if successful {
                    permissionsNeedRefresh = true
                    Task {
                        refreshedInformation = await Task.detached(priority: .utility) {
                            try? await BoundedFileSystemWork.metadata(for: presentation.url).run(timeout: 2) {
                                try ItemInformationReader().read(at: presentation.url)
                            }
                        }.value
                        permissionsNeedRefresh = refreshedInformation == nil
                    }
                }
            }
        } else {
        VStack(alignment: .leading, spacing: 18) {
            Text(L10n.string("itemInformation.title"))
                .font(.title2.weight(.semibold))

            switch presentation.status {
            case .loading:
                ProgressView(L10n.string("itemInformation.loading"))
                    .frame(maxWidth: .infinity, minHeight: 110)
            case .failed:
                ContentUnavailableView(
                    L10n.string("itemInformation.error.title"),
                    systemImage: "exclamationmark.triangle",
                    description: Text(L10n.string("itemInformation.error.message"))
                )
                .frame(maxWidth: .infinity, minHeight: 110)
            case .loaded(let information):
                let information = refreshedInformation ?? information
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 12) {
                    GridRow {
                        Text(L10n.string("itemInformation.name"))
                        Text(information.name).textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.path"))
                        Text(information.path)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.kind"))
                        Text(kindText(information)).textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.permissions"))
                        Text(permissionsText(information)).textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.size"))
                        Text(information.logicalSize.map {
                            FileEntry.formattedSize($0)
                        } ?? unavailableText)
                            .monospacedDigit()
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.created"))
                        Text(dateText(information.creationDate)).textSelection(.enabled)
                    }
                    GridRow {
                        Text(L10n.string("itemInformation.modified"))
                        Text(dateText(information.modificationDate)).textSelection(.enabled)
                    }
                    if let tags = information.tags {
                        GridRow {
                            Text(L10n.string("tags.title"))
                            Text(tags.isEmpty ? L10n.string("tags.none") : tags.map(\.name).joined(separator: ", "))
                                .textSelection(.enabled)
                        }
                    }
                    if information.kind == .symbolicLink {
                        GridRow {
                            Text(L10n.string("itemInformation.linkTarget"))
                            Text(information.symbolicLinkTarget ?? unavailableText)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(3)
                        }
                    }
                }
                .textSelection(.enabled)
                if information.kind == .folder {
                    Text(L10n.string("itemInformation.folderSize.help"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button(L10n.string("context.copyPath")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(presentation.url.path, forType: .string)
                }
                if let onEditPermissions {
                    Button(L10n.string("permissions.action")) { permissionEditor = onEditPermissions() }
                }
                Spacer()
                Button(L10n.string("dialog.close"), action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 520, idealWidth: 620, maxWidth: 760, minHeight: 280)
        }
    }
}
