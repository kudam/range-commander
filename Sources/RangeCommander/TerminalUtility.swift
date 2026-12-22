import AppKit
import Darwin
import SwiftUI
import SwiftTerm

final class EmbeddedTerminalView: LocalProcessTerminalView {
    var sendInput: ((ArraySlice<UInt8>) -> Void)?
    var openURL: ((String) -> Void)?
    private var isPasting = false

    static func make() -> EmbeddedTerminalView {
        let view = EmbeddedTerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 190))
        // OSC 133 prompt clicks must not send cursor movement to the shell.
        view.getTerminal().semanticPromptClickBehavior = .disabled
        return view
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        // SwiftTerm now also opens existing paths on Command-click. Keep URL links only.
        guard URL(string: link)?.scheme != nil else { return }
        if let openURL { openURL(link) }
        else { super.requestOpenLink(source: source, link: link, params: params) }
    }

    override func paste(_ sender: Any) {
        // SwiftTerm sends pasted text synchronously through the same delegate as keystrokes.
        isPasting = true
        defer { isPasting = false }
        super.paste(sender)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        // Preserve Option-arrow word jumps in zsh and bash unless the client negotiated Kitty keys.
        var input = data
        if !isPasting, data.count == 6, source.getTerminal().keyboardEnhancementFlags.isEmpty {
            if data.elementsEqual("\u{1b}[1;3D".utf8) { input = [0x1b, 0x62] }
            if data.elementsEqual("\u{1b}[1;3C".utf8) { input = [0x1b, 0x66] }
        }
        if let sendInput { sendInput(input) }
        else { super.send(source: source, data: input) }
    }
}

/// Window-owned utility state; switching tabs never starts or replaces a running shell.
@MainActor
final class TerminalUtilityState: NSObject, ObservableObject, @preconcurrency LocalProcessTerminalViewDelegate {
    enum Selection { case transfers, terminal }
    static let terminalHeight: CGFloat = 220

    @Published private(set) var selection: Selection = .transfers
    @Published private(set) var initialDirectory: URL?
    @Published private(set) var errorMessage: String?
    @Published private(set) var terminal = EmbeddedTerminalView.make()
    @Published private(set) var isClosing = false
    @Published private(set) var hasEnded = false
    @Published private(set) var exitCode: Int32?
    @Published var showsCloseConfirmation = false
    private(set) var didStart = false
    private let shell: () -> TerminalShellLaunch
    var hasSession: Bool { initialDirectory != nil }

    init(shell: @escaping () -> TerminalShellLaunch = TerminalShellLaunch.userLoginShell) {
        self.shell = shell
        super.init()
    }

    var selectedUtilityHeight: CGFloat? {
        selection == .terminal ? Self.terminalHeight : nil
    }

    static func localDirectory(for panel: PanelModel) -> URL? {
        guard !panel.isRemoteReadOnly, !panel.isBrowsingArchive else { return nil }
        return panel.directory
    }

    static func ownsResponder(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let value = current {
            if value is SwiftTerm.TerminalView { return true }
            current = value.nextResponder
        }
        return false
    }

    func select(_ selection: Selection, directory: URL? = nil) {
        self.selection = selection
        if selection == .transfers, Self.ownsResponder(terminal.window?.firstResponder) {
            terminal.window?.makeFirstResponder(nil)
        }
        guard selection == .terminal, !hasSession, !isClosing else { return }
        guard let directory, directory.isFileURL else {
            errorMessage = L10n.string("terminal.localRequired")
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            errorMessage = L10n.string("terminal.directoryUnavailable")
            return
        }
        initialDirectory = directory
        errorMessage = nil
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func processTerminated(source: SwiftTerm.TerminalView, exitCode: Int32?) {
        guard source === terminal, hasSession, !isClosing else { return }
        // SwiftTerm on macOS forwards the raw waitpid status.
        self.exitCode = exitCode.flatMap { ($0 & 0x7f) == 0 ? ($0 >> 8) & 0xff : nil }
        hasEnded = true
        if Self.ownsResponder(terminal.window?.firstResponder) { terminal.window?.makeFirstResponder(nil) }
    }

    func restart(directory: URL?) {
        guard hasEnded else { return }
        closeSession()
        select(.terminal, directory: directory)
    }

    func startIfNeeded() {
        guard !didStart, !isClosing, let initialDirectory else { return }
        didStart = true
        terminal.processDelegate = self
        let launch = shell()
        terminal.startProcess(executable: launch.executable, args: launch.arguments, execName: launch.execName,
                              currentDirectory: initialDirectory.path)
        if !terminal.process.running {
            errorMessage = L10n.string("terminal.startFailed")
        }
    }

    func requestClose() {
        guard hasSession, !isClosing else { return }
        if terminal.process.running {
            showsCloseConfirmation = true
        } else {
            closeSession()
        }
    }

    func closeSession() {
        guard !isClosing else { return }
        showsCloseConfirmation = false
        isClosing = true
        // Invalidate deferred startup before the old representable is removed.
        initialDirectory = nil
        didStart = false
        hasEnded = false
        exitCode = nil
        errorMessage = nil
        selection = .transfers
        let oldTerminal = terminal
        if Self.ownsResponder(oldTerminal.window?.firstResponder) {
            oldTerminal.window?.makeFirstResponder(nil)
        }
        TerminalProcessShutdown.stop(oldTerminal) { [weak self] in
            guard let self else { return }
            // A new emulator clears scrollback and prevents late old-session output
            // or callbacks from being delivered to the next shell.
            self.terminal = EmbeddedTerminalView.make()
            self.isClosing = false
        }
    }

    func stop() {
        TerminalProcessShutdown.stop(terminal)
    }
}

/// How the terminal starts the user's shell. The path is executed directly; nothing is
/// put into a command line that a shell would interpret.
struct TerminalShellLaunch: Equatable, Sendable {
    static let fallbackShell = "/bin/zsh"

    let executable: String
    let arguments: [String]
    /// argv[0]. A leading "-" starts a login shell, as Terminal does, so zsh, bash and fish
    /// read their login files (for example the PATH that Homebrew adds there). On a
    /// terminal every one of them is interactive without an option.
    let execName: String

    static func login(_ executable: String) -> Self {
        Self(executable: executable, arguments: [], execName: "-" + (executable as NSString).lastPathComponent)
    }

    /// The login shell from the user record, else `$SHELL`, else zsh.
    static func userLoginShell() -> Self {
        let record = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        let shells = try? String(contentsOfFile: "/etc/shells", encoding: .utf8)
        return userLoginShell(userRecordShell: record,
                              environmentShell: ProcessInfo.processInfo.environment["SHELL"],
                              allowedShells: shells.map(allowedShells(fromShellsFile:)),
                              isExecutableFile: isExecutableFile)
    }

    /// A candidate is used only as an absolute path to an executable regular file that
    /// /etc/shells lists. When /etc/shells cannot be read, the file check alone decides.
    static func userLoginShell(
        userRecordShell: String?, environmentShell: String?, allowedShells: Set<String>?,
        isExecutableFile: (String) -> Bool
    ) -> Self {
        let shell = [userRecordShell, environmentShell].compactMap { $0 }.first { path in
            path.hasPrefix("/") && (allowedShells?.contains(path) ?? true) && isExecutableFile(path)
        }
        return login(shell ?? fallbackShell)
    }

    static func allowedShells(fromShellsFile contents: String) -> Set<String> {
        Set(contents.split(whereSeparator: \.isNewline).compactMap { line in
            let path = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path
        })
    }

    private static func isExecutableFile(_ path: String) -> Bool {
        var status = stat()
        return stat(path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }
}

struct TerminalUtilityView: View {
    @ObservedObject var state: TerminalUtilityState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let directory = state.initialDirectory {
                Text(state.hasEnded ? (state.exitCode.map { L10n.string("terminal.endedCode", Int($0)) } ?? L10n.string("terminal.ended")) : L10n.string("terminal.startedIn", directory.path))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                EmbeddedTerminal(state: state)
                    .id(ObjectIdentifier(state.terminal))
                    .frame(minHeight: 180)
            } else {
                Text(state.isClosing ? L10n.string("terminal.closing") : (state.errorMessage ?? L10n.string("terminal.lazy")))
                    .foregroundStyle(.secondary).padding(12)
            }
            if state.hasSession, let error = state.errorMessage {
                Text(error).foregroundStyle(.secondary)
            }
        }
        .onDisappear { state.stop() }
    }
}

private struct EmbeddedTerminal: NSViewRepresentable {
    @ObservedObject var state: TerminalUtilityState

    final class Coordinator {
        private var terminationObserver: NSObjectProtocol?
        var terminalSelected = false

        init(view: LocalProcessTerminalView) {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak view] _ in
                MainActor.assumeIsolated {
                    if let view { TerminalProcessShutdown.stop(view) }
                }
            }
        }

        deinit {
            if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(view: state.terminal) }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        state.terminal.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        state.terminal.nativeForegroundColor = .textColor
        state.terminal.nativeBackgroundColor = .textBackgroundColor
        state.terminal.setAccessibilityLabel(L10n.string("terminal.title"))
        return state.terminal
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        view.nativeForegroundColor = .textColor
        view.nativeBackgroundColor = .textBackgroundColor
        // Defer until the representable is mounted and laid out, not during body evaluation.
        let focusRequested = state.selection == .terminal && !context.coordinator.terminalSelected
        context.coordinator.terminalSelected = state.selection == .terminal
        DispatchQueue.main.async {
            guard view.window != nil, view === state.terminal, state.hasSession, !state.isClosing else { return }
            state.startIfNeeded()
            if focusRequested, state.selection == .terminal, !state.hasEnded { view.window?.makeFirstResponder(view) }
        }
    }

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: Coordinator) {
        TerminalProcessShutdown.stop(view)
    }
}

/// SwiftTerm owns PTY cleanup, but its SIGTERM-only terminate API does not stop
/// an interactive shell reliably or terminate the foreground job's process group.
@MainActor
private enum TerminalProcessShutdown {
    static func stop(_ view: LocalProcessTerminalView, completion: (@MainActor () -> Void)? = nil) {
        guard view.process.running else {
            completion?()
            return
        }
        let shell = view.process.shellPid
        let foreground = tcgetpgrp(view.process.childfd)
        // Explicit session close is destructive and confirmed in the UI. Stop the
        // foreground command before closing its PTY; never signal our app group.
        if foreground > 0, foreground != shell, foreground != getpgrp() {
            kill(-foreground, SIGKILL)
        }
        if shell > 0 { kill(shell, SIGHUP) }
        view.terminate()
        guard shell > 0 else {
            completion?()
            return
        }
        // Upstream terminate cancels its exit monitor. Reap the owned shell off
        // the UI thread and force termination if the shell ignores the hangup.
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            var result: pid_t = 0
            for _ in 0..<25 {
                result = waitpid(shell, &status, WNOHANG)
                if result != 0 { break }
                usleep(10_000)
            }
            if result == 0 {
                kill(shell, SIGKILL)
                while waitpid(shell, &status, 0) == -1, errno == EINTR {}
            }
            DispatchQueue.main.async { completion?() }
        }
    }
}
