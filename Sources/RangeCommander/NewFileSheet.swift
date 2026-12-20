import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = L10n.string("file.new.defaultName")
    @State private var errorMessage: String?
    let onCreate: (String) -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("file.new.title")).font(.title2).bold()
            TextField(L10n.string("field.name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.string("dialog.cancel")) { dismiss() }
                Button(L10n.string("file.new.create"), action: create)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .secondaryScreenStyle()
    }

    private func create() {
        if let error = onCreate(name) {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}

/// #208: the name of a symbolic link to `source`, made in the other panel's `destination`.
struct SymbolicLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var errorMessage: String?
    let source: String
    let destination: String
    let onCreate: (String) -> String?

    init(defaultName: String, source: String, destination: String, onCreate: @escaping (String) -> String?) {
        _name = State(initialValue: defaultName)
        self.source = source
        self.destination = destination
        self.onCreate = onCreate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("symbolicLink.title")).font(.title2).bold()
            TextField(L10n.string("field.name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("symbolicLink.target", source))
                Text(L10n.string("symbolicLink.destination", destination))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.middle)
            .textSelection(.enabled)
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.string("dialog.cancel")) { dismiss() }
                Button(L10n.string("symbolicLink.create"), action: create)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .secondaryScreenStyle()
    }

    private func create() {
        if let error = onCreate(name) {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}
