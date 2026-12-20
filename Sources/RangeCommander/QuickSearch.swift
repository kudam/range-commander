import AppKit
import SwiftUI

enum QuickSearch {
    static func matches(query: String, in entries: [FileEntry]) -> [FileEntry] {
        guard !query.isEmpty else { return [] }
        return entries.filter { matches(query: query, name: $0.name) }
    }

    /// The panel's live filter matcher, also used by Select by Mask and Advanced Search.
    /// A query with an unescaped `*` is a mask for the whole name (`*.pdf`); without one it
    /// matches any part of the name. `caseSensitive` skips only the case folding; canonical
    /// precomposition always applies.
    static func matches(query: String, name: String, caseSensitive: Bool = false) -> Bool {
        guard !query.isEmpty else { return true }
        let pattern = Array(normalized(query, caseSensitive: caseSensitive))
        let candidate = Array(normalized(name, caseSensitive: caseSensitive))
        let tokens = tokens(from: pattern)
        if !tokens.contains(.wildcard) {
            return String(candidate).contains(String(tokens.compactMap(\.literal)))
        }
        return glob(tokens, matches: candidate)
    }

    private static func normalized(_ text: String, caseSensitive: Bool) -> String {
        let composed = text.precomposedStringWithCanonicalMapping
        guard !caseSensitive else { return composed }
        return composed.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private enum Token: Equatable {
        case wildcard
        case literal(Character)

        var literal: Character? {
            if case .literal(let character) = self { return character }
            return nil
        }
    }

    private static func tokens(from characters: [Character]) -> [Token] {
        var result: [Token] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count,
               characters[index + 1] == "\\" || characters[index + 1] == "*" {
                result.append(.literal(characters[index + 1]))
                index += 2
            } else if character == "*" {
                if result.last != .wildcard { result.append(.wildcard) }
                index += 1
            } else {
                result.append(.literal(character))
                index += 1
            }
        }
        return result
    }

    private static func glob(_ pattern: [Token], matches text: [Character]) -> Bool {
        var previous = Array(repeating: false, count: text.count + 1)
        previous[0] = true
        for token in pattern {
            var current = Array(repeating: false, count: text.count + 1)
            if token == .wildcard { current[0] = previous[0] }
            for index in 1..<(text.count + 1) {
                switch token {
                case .wildcard:
                    current[index] = previous[index] || current[index - 1]
                case .literal(let character):
                    current[index] = previous[index - 1] && text[index - 1] == character
                }
            }
            previous = current
        }
        return previous[text.count]
    }
}

enum LiveFilterKeyAction: Equatable {
    case open
    case previous
    case next
    case insert(String)
    case activate
    case cancel
}

enum LiveFilterKeyRouting {
    /// Space belongs to the actual responder: table selection or ordinary text input.
    /// The global printable-character bridge must never dispatch it a second time.
    static func defersSpaceToResponder(keyCode: UInt16, characters: String?) -> Bool {
        keyCode == 49 || characters == " "
    }

    static func listHasFocus(firstResponder: NSResponder?) -> Bool {
        var responder = firstResponder
        var visited = Set<ObjectIdentifier>()
        while let current = responder, visited.insert(ObjectIdentifier(current)).inserted {
            if current is NSTableView || current is FileIconGridView.CollectionView || (current as? NSView)?.accessibilityRole() == .list { return true }
            responder = current.nextResponder
        }
        return false
    }

    static func archiveListHasFocus(firstResponder: NSResponder?, window: NSWindow) -> Bool {
        listHasFocus(firstResponder: firstResponder) || firstResponder === window
    }

    static func action(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?,
        charactersIgnoringModifiers: String?,
        filterActive: Bool,
        listFocused: Bool,
        textInputFocused: Bool
    ) -> LiveFilterKeyAction? {
        guard !textInputFocused,
              !defersSpaceToResponder(keyCode: keyCode, characters: characters) else { return nil }
        if modifiers.intersection([.command, .shift]) == [.command, .shift],
           charactersIgnoringModifiers?.lowercased() == "f" {
            return .open
        }
        if filterActive && keyCode == 53 { return .cancel }
        guard listFocused else { return nil }
        if filterActive {
            switch keyCode {
            case 126: return .previous // Up
            case 125: return .next // Down
            case 36, 76: return .activate // Return / keypad Enter
            default: break
            }
        }
        guard modifiers.intersection([.command, .control, .option]).isEmpty,
              let characters, characters.unicodeScalars.count == 1,
              let scalar = characters.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              scalar.properties.generalCategory != .privateUse else { return nil }
        return .insert(characters)
    }
}

struct QuickSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusRequest: Int?
    /// Taking focus selects the text, as in other macOS search fields. When the text was
    /// typed in the list just before, the caret goes after it instead.
    var selectsTextOnFocus = true
    var isBordered = true
    var fontSize: CGFloat = NSFont.smallSystemFontSize
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.stringValue = text
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = isBordered
        field.drawsBackground = isBordered
        if isBordered { field.bezelStyle = .roundedBezel }
        field.focusRingType = isBordered ? .default : .none
        field.font = .systemFont(ofSize: fontSize)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if let focusRequest,
           context.coordinator.handledFocusRequest != focusRequest,
           let window = field.window {
            context.coordinator.handledFocusRequest = focusRequest
            let selectsText = selectsTextOnFocus
            DispatchQueue.main.async { [weak field, weak window] in
                guard let field, let window, field.window === window,
                      window.makeFirstResponder(field), !selectsText,
                      let editor = field.currentEditor() else { return }
                // The first letters were typed in the list, so the next letter must follow them
                // instead of replacing them.
                editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickSearchField
        var handledFocusRequest: Int?

        init(_ parent: QuickSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onPrevious()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onNext()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onConfirm()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
