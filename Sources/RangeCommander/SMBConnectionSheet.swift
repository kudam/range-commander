import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SMBConnectionSheet: View {
    let recentServers: [String]
    let isConnecting: Bool
    let statusMessage: String?
    let onConnect: (String) -> Void
    let onRetry: () -> Void
    let onCancel: () -> Void

    @State private var address = "smb://"

    static func requiresMountCheck(statusMessage: String?, locale: Locale = .current) -> Bool {
        statusMessage == L10n.string("smb.connection.systemOpened", locale: locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.string("action.connectSMB"))
                .font(.title2)
                .bold()
            Text(L10n.string("smb.connection.credentialsHint"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("smb://server/share", text: $address)
                .textFieldStyle(.roundedBorder)
                .onSubmit { connect() }

            if !recentServers.isEmpty {
                Menu(L10n.string("smb.recentServers")) {
                    ForEach(recentServers, id: \.self) { server in
                        Button(server) { onConnect(server) }
                    }
                }
                .disabled(isConnecting)
            }

            if isConnecting {
                Text(L10n.string("smb.connection.handoff"))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let statusMessage {
                Text(statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L10n.string("dialog.cancel"), role: .cancel, action: onCancel)
                if Self.requiresMountCheck(statusMessage: statusMessage) {
                    Button(L10n.string("smb.connection.check"), action: onRetry)
                        .disabled(isConnecting)
                } else {
                    Button(L10n.string("remote.connect"), action: connect)
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
        .secondaryScreenStyle()
    }

    private func connect() {
        onConnect(address)
    }
}
