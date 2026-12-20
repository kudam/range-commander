import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NewFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = L10n.string("folder.new.defaultName")
    @State private var selection: TextSelection?
    @FocusState private var nameFocused: Bool
    @State private var errorMessage: String?
    var isRemote = false
    /// Returns the error to show under the field; the sheet then stays open (#241).
    let onCreate: (String) -> String?

    static func validatedName(for rawName: String) -> String? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SafeFileOperations.isValidNewItemName(trimmed) else { return nil }
        return trimmed
    }

    static func validationError(for rawName: String) -> String? {
        validatedName(for: rawName) == nil ? FileManagerError.invalidName.localizedDescription : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("folder.new.defaultName")).font(.title2).bold()
            if isRemote { Text(L10n.string("remote.mutation.noUndo")).font(.callout).foregroundStyle(.secondary) }
            TextField(L10n.string("field.name"), text: $name, selection: $selection)
                .focused($nameFocused)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L10n.string("folder.new.nameLabel"))
                .onSubmit(submit)
                .onChange(of: name) { errorMessage = nil }
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L10n.string("dialog.cancel")) { dismiss() }
                Button(L10n.string("folder.new.create"), action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(Self.validatedName(for: name) == nil)
            }
        }
        .padding(20)
        .frame(width: 360)
        .secondaryScreenStyle()
        .onAppear(perform: focusWholeName)
    }

    private func submit() {
        guard let validName = Self.validatedName(for: name) else {
            show(Self.validationError(for: name))
            return
        }
        if let error = onCreate(validName) {
            show(error)
        } else {
            dismiss()
        }
    }

    /// The typed name stays, selected, so it can be retyped at once.
    private func show(_ error: String?) {
        errorMessage = error
        focusWholeName()
    }

    private func focusWholeName() {
        selection = TextSelection(range: name.startIndex..<name.endIndex)
        nameFocused = true
    }
}
