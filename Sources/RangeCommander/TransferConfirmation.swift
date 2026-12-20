import AppKit

/// A metadata-only summary. Presenting or cancelling this prompt never submits a job.
struct TransferConfirmation {
    let kind: FileOperationProgress.Kind
    let entries: [FileEntry]
    let destination: URL
    var remoteDestination: RemoteLocation? = nil
    var destinationPanel: PanelID = .right
    /// A move to or from a server deletes its sources and has no Undo (#218).
    var cannotBeUndone = false

    var title: String { L10n.string(kind == .move ? "transfer.confirm.move" : "transfer.confirm.copy") }
    var action: String { L10n.string(kind == .move ? "toolbar.move" : "toolbar.copy") }
    var summary: String {
        let selection = PanelSelectionSummary.summarize(entries: entries, selectedIDs: Set(entries.map(\.id)), filter: "")
        var text = entries.count == 1 ? entries[0].name : L10n.string("transfer.confirm.count", entries.count)
        if selection.knownFileCount == entries.count, !selection.sizeOverflowed {
            text += "\n" + FileEntry.formattedSize(selection.knownFileBytes)
        }
        if let remoteDestination { text += "\n" + remoteDestination.displayPath(destination.path) }
        if cannotBeUndone { text += "\n\n" + L10n.string("transfer.confirm.moveNoUndo") }
        return text
    }

    @MainActor
    func present() -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = summary
        alert.addButton(withTitle: action).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.string("dialog.cancel")).keyEquivalent = "\u{1b}"
        let folderName = destination.lastPathComponent.isEmpty ? "/" : destination.lastPathComponent
        let label = NSTextField(labelWithString: L10n.string("transfer.confirm.destinationContext", folderName, destinationPanel.title))
        label.lineBreakMode = .byTruncatingMiddle
        let path = NSTextField(string: destination.path)
        path.setAccessibilityLabel(L10n.string("transfer.confirm.destination"))
        path.widthAnchor.constraint(equalToConstant: 480).isActive = true
        let stack = NSStackView(views: [label, path])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 480, height: 54)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = path
        DispatchQueue.main.async {
            guard let editor = path.currentEditor() else { return }
            editor.selectedRange = NSRange(location: (path.stringValue as NSString).length, length: 0)
            editor.scrollRangeToVisible(editor.selectedRange)
        }
        guard AppModel.presentPrompt(alert) == .alertFirstButtonReturn else { return nil }
        return path.stringValue
    }
}

enum TransferDestinationError: LocalizedError {
    case invalidPath, missingDirectory(String)
    var errorDescription: String? {
        switch self {
        case .invalidPath: L10n.string("transfer.confirm.invalidPath")
        case .missingDirectory(let path): L10n.string("transfer.confirm.missingDirectory", path)
        }
    }
}

extension AppModel {
    var confirmsCopyAndMove: Bool {
        sessionDefaults.object(forKey: "confirmCopyAndMove") as? Bool ?? true
    }

    func confirmedTransferDestination(_ path: String, isRemote: Bool) async throws -> URL {
        try await Self.validatedTransferDestination(path, isRemote: isRemote,
                                                    validator: transferDestinationValidator,
                                                    timeout: transferDestinationTimeout)
    }

    static func validatedTransferDestination(
        _ input: String, isRemote: Bool = false,
        validator: @escaping @Sendable (URL) -> Bool = { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        }, timeout: TimeInterval = 1
    ) async throws -> URL {
        let url = try transferDestinationURL(input, isRemote: isRemote)
        if !isRemote {
            let exists = try await BoundedFileSystemWork.metadata(for: url).run(timeout: timeout, key: url.path) {
                validator(url)
            }
            guard exists else { throw TransferDestinationError.missingDirectory(url.path) }
        }
        return url
    }

    nonisolated static func transferDestinationURL(_ input: String, isRemote: Bool = false) throws -> URL {
        let path = isRemote ? input : (input as NSString).expandingTildeInPath
        let absolute = isRemote ? RemotePath.isAbsolute(path) : path.hasPrefix("/")
        guard absolute, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw TransferDestinationError.invalidPath
        }
        if isRemote {
            // Only the path is editable. A file URL would decompose the server's UTF-8 bytes, so
            // "." and ".." are resolved by name here, as the file URL standardization did before.
            var parts: [String] = []
            for part in RemotePath.components(path) where part != "." {
                if part == ".." { _ = parts.popLast() } else { parts.append(part) }
            }
            var components = URLComponents()
            components.path = "/" + parts.joined(separator: "/")
            guard let url = components.url else { throw TransferDestinationError.invalidPath }
            return url
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    static func validatedArchiveTransferDestination(_ input: String, isRemote: Bool = false) throws -> URL {
        let path = isRemote ? input : (input as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw TransferDestinationError.invalidPath
        }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        if !isRemote {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
                throw TransferDestinationError.missingDirectory(url.path)
            }
        }
        return url
    }
}
