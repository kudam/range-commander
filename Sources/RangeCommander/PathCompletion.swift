import AppKit
import Darwin
import Foundation
import SwiftUI

struct PathCompletionLimits: Equatable, Sendable {
    var maxEntries: Int = 5_000
    var maxDuration: TimeInterval = 0.5

    static let `default` = PathCompletionLimits()
}

enum PathCompletionResult: Equatable, Sendable {
    case noMatch
    case single(completedText: String)
    case multiple(displayPrefix: String, commonPrefixText: String, candidates: [String], caseSensitive: Bool)
}

/// Tracks the latest in-flight Tab completion request so late results from an earlier
/// keystroke, cursor move, or earlier Tab are discarded on the main actor.
struct PathCompletionSession: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var expectedText: String?
    private(set) var expectedSelection: NSRange?

    mutating func beginRequest(text: String, selection: NSRange) -> UInt64 {
        generation &+= 1
        expectedText = text
        expectedSelection = selection
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
        expectedText = nil
        expectedSelection = nil
    }

    func shouldApply(token: UInt64, currentText: String, currentSelection: NSRange) -> Bool {
        token == generation
            && expectedText == currentText
            && expectedSelection == currentSelection
    }
}

enum PathCompletion {
    enum ParsedPath: Equatable, Sendable {
        case tildeRoot(homeDirectory: URL)
        case directoryEntry(displayPrefix: String, parentDirectory: URL, prefix: String)

        var workDirectory: URL {
            switch self {
            case .tildeRoot(let home): return home
            case .directoryEntry(_, let parent, _): return parent
            }
        }
    }

    /// Expands a leading `~` or `~/` to `homeDirectory` for local navigation.
    /// Other forms such as `~user` are intentionally left untouched.
    static func expandTilde(
        in path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let home = homeDirectory.standardizedFileURL.path
        if path == "~" { return home }
        guard path.hasPrefix("~/") else { return path }
        let suffix = String(path.dropFirst(2))
        if suffix.isEmpty { return home }
        return home == "/" ? "/" + suffix : home + "/" + suffix
    }

    /// Tab completes only when the caret is at the end of the text, or a non-empty
    /// selection ends at the end of the text (such as select-all after ⌘L).
    static func isSelectionAtEnd(_ selectedRange: NSRange, textLength: Int) -> Bool {
        guard selectedRange.location != NSNotFound,
              selectedRange.location >= 0,
              selectedRange.length >= 0 else { return false }
        return NSMaxRange(selectedRange) == textLength
    }

    static func parse(
        path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ParsedPath? {
        if path == "~" {
            return .tildeRoot(homeDirectory: homeDirectory.standardizedFileURL)
        }
        guard path.hasPrefix("~/") || path.hasPrefix("/"),
              let lastSlash = path.lastIndex(of: "/") else {
            return nil
        }
        let displayPrefix = String(path[...lastSlash])
        let prefix = String(path[path.index(after: lastSlash)...])
        let expandedParent = expandTilde(in: displayPrefix, homeDirectory: homeDirectory)
        let parentDirectory = URL(fileURLWithPath: expandedParent, isDirectory: true).standardizedFileURL
        return .directoryEntry(displayPrefix: displayPrefix, parentDirectory: parentDirectory, prefix: prefix)
    }

    /// Runs synchronously on a background queue; reads directory names and metadata only,
    /// never file contents or ubiquitous download APIs.
    static func complete(
        path: String,
        showHidden: Bool,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        caseSensitive: Bool? = nil,
        limits: PathCompletionLimits = .default,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        shouldCancel: () -> Bool = { false }
    ) -> PathCompletionResult {
        guard let parsed = parse(path: path, homeDirectory: homeDirectory) else {
            return .noMatch
        }
        switch parsed {
        case .tildeRoot(let home):
            return canonicalExistingDirectory(home) != nil ? .single(completedText: "~/") : .noMatch
        case .directoryEntry(let displayPrefix, let parentDirectory, let prefix):
            guard let canonicalParent = canonicalExistingDirectory(parentDirectory) else {
                return .noMatch
            }
            let isCaseSensitive: Bool
            if let caseSensitive {
                isCaseSensitive = caseSensitive
            } else {
                let volumeValues = try? canonicalParent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                isCaseSensitive = volumeValues?.volumeSupportsCaseSensitiveNames ?? false
            }

            let includeHidden = showHidden || prefix.hasPrefix(".")
            var options: FileManager.DirectoryEnumerationOptions = [
                .skipsSubdirectoryDescendants,
                .skipsPackageDescendants
            ]
            if !includeHidden {
                options.insert(.skipsHiddenFiles)
            }

            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey]
            guard let enumerator = FileManager.default.enumerator(
                at: canonicalParent,
                includingPropertiesForKeys: keys,
                options: options
            ) else {
                return .noMatch
            }

            let deadline = now() + limits.maxDuration
            var visited = 0
            var matches: [String] = []

            while let itemURL = enumerator.nextObject() as? URL {
                if shouldCancel() { return .noMatch }
                if visited >= limits.maxEntries { break }
                if now() >= deadline { break }
                visited += 1

                let name = itemURL.lastPathComponent
                guard matchesPrefix(name, prefix: prefix, caseSensitive: isCaseSensitive) else { continue }

                let values = try? itemURL.resourceValues(forKeys: Set(keys))
                let isHidden = (values?.isHidden == true) || name.hasPrefix(".")
                if !includeHidden && isHidden { continue }

                guard isNavigableDirectory(itemURL, resourceValues: values) else { continue }
                matches.append(name)
            }

            if shouldCancel() || matches.isEmpty { return .noMatch }
            if matches.count == 1 {
                return .single(completedText: displayPrefix + matches[0] + "/")
            }

            let sorted = matches.sorted { left, right in
                let comparison = left.localizedStandardCompare(right)
                return comparison == .orderedSame ? left < right : comparison == .orderedAscending
            }
            let common = longestCommonPrefix(of: sorted, typedPrefix: prefix, caseSensitive: isCaseSensitive)
            return .multiple(
                displayPrefix: displayPrefix,
                commonPrefixText: displayPrefix + common,
                candidates: sorted,
                caseSensitive: isCaseSensitive
            )
        }
    }

    /// Converts folder name candidates into strings relative to AppKit's `forPartialWordRange`
    /// so inserting any choice produces `displayPrefix + candidate + "/"`, even when the name
    /// contains spaces, dots, hyphens, or when the path ends in `/`.
    static func completions(
        forPartialWordRange charRange: NSRange,
        in text: String,
        displayPrefix: String,
        candidates: [String],
        caseSensitive: Bool
    ) -> [String] {
        let nsText = text as NSString
        guard charRange.location != NSNotFound,
              charRange.location >= 0,
              charRange.length >= 0,
              NSMaxRange(charRange) <= nsText.length,
              text.hasPrefix(displayPrefix) else {
            return []
        }

        let displayPrefixLength = (displayPrefix as NSString).length
        let typedRangeEnd = NSMaxRange(charRange)
        let currentTypedPrefix: String
        if typedRangeEnd >= displayPrefixLength {
            currentTypedPrefix = nsText.substring(
                with: NSRange(location: displayPrefixLength, length: typedRangeEnd - displayPrefixLength)
            )
        } else {
            currentTypedPrefix = ""
        }

        let eligible = candidates.filter {
            matchesPrefix($0, prefix: currentTypedPrefix, caseSensitive: caseSensitive)
        }
        guard !eligible.isEmpty else { return [] }

        if charRange.location < displayPrefixLength {
            let prefixInsideRange = nsText.substring(
                with: NSRange(location: charRange.location, length: displayPrefixLength - charRange.location)
            )
            return eligible.map { prefixInsideRange + $0 + "/" }
        }
        if charRange.location == displayPrefixLength {
            return eligible.map { $0 + "/" }
        }

        let alreadyBeforeRange = nsText.substring(
            with: NSRange(location: displayPrefixLength, length: charRange.location - displayPrefixLength)
        )
        let options: String.CompareOptions = caseSensitive ? [.anchored] : [.anchored, .caseInsensitive]
        return eligible.compactMap { candidate in
            let withSlash = candidate + "/"
            guard let range = withSlash.range(of: alreadyBeforeRange, options: options) else {
                return nil
            }
            return String(withSlash[range.upperBound...])
        }
    }

    static func matchesPrefix(_ name: String, prefix: String, caseSensitive: Bool) -> Bool {
        guard !prefix.isEmpty else { return true }
        let options: String.CompareOptions = caseSensitive ? [.anchored] : [.anchored, .caseInsensitive]
        return name.range(of: prefix, options: options) != nil
    }

    private static func longestCommonPrefix(
        of candidates: [String],
        typedPrefix: String,
        caseSensitive: Bool
    ) -> String {
        guard !candidates.isEmpty else { return typedPrefix }
        let arrays = candidates.map(Array.init)
        let typedCharacters = Array(typedPrefix)
        let minLength = arrays.map(\.count).min() ?? 0
        var result: [Character] = []
        result.reserveCapacity(minLength)

        for index in 0..<minLength {
            let reference = arrays[0][index]
            var allExact = true
            var allMatch = true
            for candidate in arrays.dropFirst() {
                let other = candidate[index]
                if other == reference { continue }
                allExact = false
                if caseSensitive || !charactersEqualCaseInsensitive(reference, other) {
                    allMatch = false
                    break
                }
            }
            guard allMatch else { break }

            if allExact {
                result.append(reference)
            } else if index < typedCharacters.count,
                      charactersEqualCaseInsensitive(typedCharacters[index], reference) {
                result.append(typedCharacters[index])
            } else {
                result.append(reference)
            }
        }

        let computed = String(result)
        // Guard against unusual Unicode case foldings ever shortening the typed text.
        if !typedPrefix.isEmpty,
           !matchesPrefix(computed, prefix: typedPrefix, caseSensitive: caseSensitive) {
            return typedPrefix
        }
        return computed
    }

    private static func charactersEqualCaseInsensitive(_ left: Character, _ right: Character) -> Bool {
        String(left).compare(String(right), options: .caseInsensitive) == .orderedSame
    }

    private static func canonicalExistingDirectory(_ url: URL) -> URL? {
        let resolvedPath = url.path.withCString { realpath($0, nil) }
        guard let resolvedPath else { return nil }
        defer { free(resolvedPath) }
        let canonical = URL(fileURLWithPath: String(cString: resolvedPath), isDirectory: true)
        let values = try? canonical.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true else { return nil }
        return canonical
    }

    /// Mirrors panel navigation: folders, packages (`.app`, etc. have `isDirectory == true`
    /// and are opened as directories in Range Commander), and symlinks targeting a directory.
    private static func isNavigableDirectory(_ url: URL, resourceValues: URLResourceValues?) -> Bool {
        if resourceValues?.isSymbolicLink == true {
            var info = stat()
            return url.withUnsafeFileSystemRepresentation { path in
                path.map { stat($0, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR } ?? false
            }
        }
        return resourceValues?.isDirectory == true
    }
}

private final class CompletionCancellationFlag: @unchecked Sendable {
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

final class FocusablePathNSTextField: NSTextField {
    var onMoveToWindow: (() -> Void)?
    var onRemoveFromWindow: (() -> Void)?
    var onBecomeFirstResponder: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onMoveToWindow?()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            onRemoveFromWindow?()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onBecomeFirstResponder?()
        }
        return accepted
    }
}

struct PathTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusRequest: Int
    let allowsCompletion: Bool
    let showHidden: Bool
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusablePathNSTextField {
        let field = FocusablePathNSTextField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.stringValue = text
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultHigh, for: .vertical)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let coordinator = context.coordinator
        field.onMoveToWindow = { [weak coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.applyPendingFocusIfNeeded(on: field)
        }
        field.onRemoveFromWindow = { [weak coordinator] in
            coordinator?.cancelPendingCompletion()
            coordinator?.setFocused(false)
        }
        field.onBecomeFirstResponder = { [weak coordinator] in
            coordinator?.setFocused(true)
        }
        return field
    }

    func updateNSView(_ field: FocusablePathNSTextField, context: Context) {
        context.coordinator.parent = self
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        if !context.coordinator.isApplyingCompletion,
           !context.coordinator.isPresentingCompletionList,
           field.stringValue != text {
            field.stringValue = text
        }
        context.coordinator.pendingFocusRequest = focusRequest
        context.coordinator.applyPendingFocusIfNeeded(on: field)
    }

    static func dismantleNSView(_ nsView: FocusablePathNSTextField, coordinator: Coordinator) {
        coordinator.cancelPendingCompletion()
        coordinator.setFocused(false)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        private struct ActiveCompletions {
            let displayPrefix: String
            let candidates: [String]
            let caseSensitive: Bool
        }

        var parent: PathTextField
        var pendingFocusRequest: Int = 0
        private var handledFocusRequest: Int?
        private var isFocused = false
        private(set) var isApplyingCompletion = false
        private(set) var isPresentingCompletionList = false
        private var session = PathCompletionSession()
        private var completionTask: Task<Void, Never>?
        private var cancellationFlag: CompletionCancellationFlag?
        private var activeCompletions: ActiveCompletions?

        init(_ parent: PathTextField) {
            self.parent = parent
        }

        func setFocused(_ focused: Bool) {
            guard isFocused != focused else { return }
            isFocused = focused
            parent.onFocusChange(focused)
        }

        func applyPendingFocusIfNeeded(on field: FocusablePathNSTextField) {
            guard handledFocusRequest != pendingFocusRequest,
                  let window = field.window else { return }
            handledFocusRequest = pendingFocusRequest
            DispatchQueue.main.async { [weak field, weak window] in
                guard let field, let window, field.window === window else { return }
                if window.firstResponder !== field.currentEditor() {
                    window.makeFirstResponder(field)
                }
                field.currentEditor()?.selectAll(nil)
            }
        }

        func cancelPendingCompletion() {
            cancellationFlag?.cancel()
            cancellationFlag = nil
            completionTask?.cancel()
            completionTask = nil
            session.invalidate()
            if !isPresentingCompletionList {
                activeCompletions = nil
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
            if !isApplyingCompletion && !isPresentingCompletionList {
                cancelPendingCompletion()
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            cancelPendingCompletion()
            setFocused(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertTab(_:)):
                if isPresentingCompletionList { return false }
                guard parent.allowsCompletion,
                      let field = control as? NSTextField else {
                    return true
                }
                let textLength = (textView.string as NSString).length
                guard PathCompletion.isSelectionAtEnd(textView.selectedRange, textLength: textLength) else {
                    return true
                }
                requestCompletion(in: field, textView: textView)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                // Consume Shift-Tab so it neither completes nor moves focus out of the path field.
                return true
            case #selector(NSResponder.insertNewline(_:)):
                if isPresentingCompletionList { return false }
                cancelPendingCompletion()
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if isPresentingCompletionList { return false }
                cancelPendingCompletion()
                parent.onCancel()
                return true
            default:
                return false
            }
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            completions words: [String],
            forPartialWordRange charRange: NSRange,
            indexOfSelectedItem index: UnsafeMutablePointer<Int>
        ) -> [String] {
            guard let active = activeCompletions else { return [] }
            return PathCompletion.completions(
                forPartialWordRange: charRange,
                in: textView.string,
                displayPrefix: active.displayPrefix,
                candidates: active.candidates,
                caseSensitive: active.caseSensitive
            )
        }

        private func requestCompletion(in field: NSTextField, textView: NSTextView) {
            let currentText = textView.string
            let currentSelection = textView.selectedRange
            let showHidden = parent.showHidden
            let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
            let limits = PathCompletionLimits.default

            guard let parsed = PathCompletion.parse(path: currentText, homeDirectory: homeDirectory) else {
                cancelPendingCompletion()
                return
            }

            cancellationFlag?.cancel()
            completionTask?.cancel()

            let flag = CompletionCancellationFlag()
            cancellationFlag = flag
            let token = session.beginRequest(text: currentText, selection: currentSelection)
            let workDirectory = parsed.workDirectory

            completionTask = Task { @MainActor [weak self, weak field] in
                let result = try? await BoundedFileSystemWork.directories(for: workDirectory).run(
                    timeout: limits.maxDuration + 0.15
                ) {
                    PathCompletion.complete(
                        path: currentText,
                        showHidden: showHidden,
                        homeDirectory: homeDirectory,
                        limits: limits,
                        shouldCancel: { flag.isCancelled }
                    )
                }

                guard !Task.isCancelled, !flag.isCancelled,
                      let self, let field,
                      let window = field.window,
                      let editor = field.currentEditor() as? NSTextView,
                      window.firstResponder === editor else {
                    return
                }

                guard self.session.shouldApply(
                    token: token,
                    currentText: editor.string,
                    currentSelection: editor.selectedRange
                ) else {
                    return
                }

                self.session.invalidate()
                guard let result else { return }

                switch result {
                case .noMatch:
                    return
                case .single(let completedText):
                    self.applyFieldText(completedText, in: editor)
                case .multiple(let displayPrefix, let commonPrefixText, let candidates, let caseSensitive):
                    self.applyFieldText(commonPrefixText, in: editor)
                    self.activeCompletions = ActiveCompletions(
                        displayPrefix: displayPrefix,
                        candidates: candidates,
                        caseSensitive: caseSensitive
                    )
                    self.isPresentingCompletionList = true
                    defer {
                        self.isPresentingCompletionList = false
                        self.activeCompletions = nil
                    }
                    editor.complete(nil)
                    self.parent.text = field.stringValue
                }
            }
        }

        private func applyFieldText(_ newText: String, in editor: NSTextView) {
            isApplyingCompletion = true
            defer { isApplyingCompletion = false }
            if editor.string != newText {
                let fullRange = NSRange(location: 0, length: (editor.string as NSString).length)
                if editor.shouldChangeText(in: fullRange, replacementString: newText) {
                    editor.replaceCharacters(in: fullRange, with: newText)
                    editor.didChangeText()
                } else {
                    editor.string = newText
                }
            }
            editor.selectedRange = NSRange(location: (newText as NSString).length, length: 0)
            parent.text = newText
        }
    }
}
