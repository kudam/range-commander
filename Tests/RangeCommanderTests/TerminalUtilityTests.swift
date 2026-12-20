import AppKit
import Darwin
import XCTest
@testable import RangeCommander

@MainActor
final class TerminalUtilityTests: XCTestCase {
    func testTerminalTabSwitchRetainsInitialDirectoryAndViewWithoutLaunchingShell() throws {
        let root = try sandbox()
        let state = TerminalUtilityState(shell: Self.isolatedShell)
        let view = state.terminal
        XCTAssertEqual(state.selection, .transfers)
        XCTAssertFalse(state.hasSession)
        XCTAssertNil(state.selectedUtilityHeight)
        state.select(.terminal, directory: root)
        XCTAssertEqual(state.initialDirectory, root)
        XCTAssertEqual(state.selectedUtilityHeight, TerminalUtilityState.terminalHeight)
        state.select(.transfers)
        XCTAssertTrue(state.hasSession)
        XCTAssertNil(state.selectedUtilityHeight)
        state.select(.terminal, directory: try sandbox())
        XCTAssertEqual(state.initialDirectory, root)
        XCTAssertEqual(state.selectedUtilityHeight, TerminalUtilityState.terminalHeight)
        XCTAssertTrue(state.terminal === view)
        XCTAssertFalse(state.didStart)
        XCTAssertFalse(state.terminal.process.running)
    }

    func testTerminalRequiresExistingLocalDirectoryBeforeStarting() throws {
        let state = TerminalUtilityState(shell: Self.isolatedShell)
        state.select(.terminal)
        XCTAssertFalse(state.hasSession)
        XCTAssertNotNil(state.errorMessage)
        state.select(.terminal, directory: URL(string: "sftp://example.invalid/path")!)
        XCTAssertFalse(state.hasSession)
        let root = try sandbox()
        state.select(.terminal, directory: root.appendingPathComponent("missing"))
        XCTAssertFalse(state.hasSession)
        let panel = PanelModel(directory: root)
        XCTAssertEqual(TerminalUtilityState.localDirectory(for: panel)?.path, root.path)
        panel.attachRemoteReadOnly(at: root, label: "Remote")
        XCTAssertNil(TerminalUtilityState.localDirectory(for: panel))
    }

    func testCloseClearsPreparedSessionAndReopeningUsesCurrentDirectory() throws {
        let original = try sandbox()
        let next = try sandbox()
        let state = TerminalUtilityState(shell: Self.isolatedShell)
        state.select(.terminal, directory: original)
        let originalView = state.terminal
        state.requestClose()
        XCTAssertFalse(state.hasSession)
        XCTAssertNil(state.initialDirectory)
        XCTAssertNil(state.errorMessage)
        XCTAssertFalse(state.didStart)
        XCTAssertFalse(state.isClosing)
        XCTAssertEqual(state.selection, .transfers)
        XCTAssertFalse(state.terminal === originalView)
        state.select(.terminal, directory: next)
        XCTAssertEqual(state.initialDirectory, next)
        state.requestClose()
        state.select(.terminal)
        XCTAssertFalse(state.hasSession)
        XCTAssertNotNil(state.errorMessage)
    }

    func testClosingRunningShellRequiresConfirmationAndTerminatesForegroundCommand() async throws {
        let root = try sandbox()
        let state = TerminalUtilityState(shell: Self.isolatedShell)
        state.select(.terminal, directory: root)
        state.startIfNeeded()
        defer { state.stop() }
        XCTAssertTrue(state.terminal.process.running)
        let shell = state.terminal.process.shellPid
        state.terminal.process.send(data: Array("sleep 30\n".utf8)[...])
        var foreground: pid_t = -1
        for _ in 0..<100 {
            foreground = tcgetpgrp(state.terminal.process.childfd)
            if foreground > 0, foreground != shell { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(foreground, 0)
        XCTAssertNotEqual(foreground, shell)
        state.requestClose()
        XCTAssertTrue(state.showsCloseConfirmation)
        XCTAssertTrue(state.hasSession)
        XCTAssertTrue(state.terminal.process.running)
        state.showsCloseConfirmation = false // Cancel leaves the session unchanged.
        XCTAssertEqual(state.initialDirectory, root)
        XCTAssertTrue(state.terminal.process.running)
        state.requestClose()
        state.closeSession()
        for _ in 0..<100 {
            if !state.isClosing { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(state.isClosing)
        XCTAssertFalse(state.hasSession)
        XCTAssertFalse(state.terminal.process.running)
        XCTAssertEqual(kill(shell, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        // No foreground process group may survive confirmed session closure.
        for _ in 0..<100 {
            if kill(-foreground, 0) == -1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(kill(-foreground, 0), -1)
    }

    func testShellExitCodesAndRestart() async throws {
        let root = try sandbox()
        let next = try sandbox()
        let state = TerminalUtilityState(shell: Self.isolatedShell)
        state.select(.terminal, directory: root)
        for (index, code) in [0, 7].enumerated() {
            if index > 0 { state.restart(directory: next) }
            state.startIfNeeded()
            let old = state.terminal
            old.process.send(data: Array("exit \(code)\n".utf8)[...])
            for _ in 0..<200 {
                if state.hasEnded { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(state.hasEnded)
            XCTAssertEqual(state.exitCode, Int32(code))
            XCTAssertTrue(state.terminal === old)
            if index > 0 { XCTAssertEqual(state.initialDirectory, next) }
        }
        state.requestClose()
        XCTAssertFalse(state.showsCloseConfirmation)
        XCTAssertFalse(state.hasSession)
    }

    /// Only injected values: the owner's shell and its configuration are never used.
    func testTerminalStartsTheUsersLoginShellAndFallsBackToZsh() {
        let fish = "/opt/homebrew/bin/fish"
        let bash = "/bin/bash"
        let spaced = "/Users/fixture/My Shells/nu"
        let allowed: Set<String> = [fish, bash, "/bin/zsh", spaced]
        func resolve(_ record: String?, _ environment: String?, allowed: Set<String>? = allowed,
                     executable: Set<String> = [fish, bash, "/bin/zsh", spaced]) -> TerminalShellLaunch {
            TerminalShellLaunch.userLoginShell(userRecordShell: record, environmentShell: environment,
                                               allowedShells: allowed, isExecutableFile: executable.contains)
        }
        let zsh = TerminalShellLaunch(executable: "/bin/zsh", arguments: [], execName: "-zsh")

        // The user record comes first; argv[0] "-name" makes it a login shell.
        XCTAssertEqual(resolve(fish, bash), TerminalShellLaunch(executable: fish, arguments: [], execName: "-fish"))
        XCTAssertEqual(resolve(nil, bash), TerminalShellLaunch(executable: bash, arguments: [], execName: "-bash"))
        XCTAssertEqual(resolve("", bash).executable, bash)
        // The path is passed as it is; no shell interprets it.
        XCTAssertEqual(resolve(spaced, nil), TerminalShellLaunch(executable: spaced, arguments: [], execName: "-nu"))
        // A relative, unlisted, missing or non-executable shell is skipped.
        XCTAssertEqual(resolve("fish", bash).executable, bash)
        XCTAssertEqual(resolve("/usr/local/bin/evil", bash).executable, bash)
        XCTAssertEqual(resolve(fish, bash, executable: [bash]).executable, bash)
        // Without a usable candidate the terminal starts zsh as a login shell.
        XCTAssertEqual(resolve(nil, nil), zsh)
        XCTAssertEqual(resolve("/bin/rm", "relative/sh"), zsh)
        XCTAssertEqual(resolve(fish, nil, executable: []), zsh)
        // When /etc/shells cannot be read, an executable absolute path is enough.
        XCTAssertEqual(resolve(fish, nil, allowed: nil).executable, fish)

        XCTAssertEqual(TerminalShellLaunch.allowedShells(fromShellsFile: """
            # List of acceptable shells for chpass(1).
            /bin/bash
              /bin/zsh  \n
            /opt/homebrew/bin/fish # added by brew

            """), ["/bin/bash", "/bin/zsh", "/opt/homebrew/bin/fish"])
    }

    func testTerminalStartsTheChosenExecutableWithItsLoginName() async throws {
        let root = try sandbox()
        // A harmless stand-in for a shell, so no shell or its configuration runs.
        let launch = TerminalShellLaunch(executable: "/bin/sleep", arguments: ["30"], execName: "-sleep")
        let state = TerminalUtilityState(shell: { launch })
        state.select(.terminal, directory: root)
        state.startIfNeeded()
        defer { state.stop() }
        XCTAssertTrue(state.terminal.process.running)
        // The child may not have replaced its image yet.
        var arguments = Self.arguments(of: state.terminal.process.shellPid)
        for _ in 0..<100 where arguments != ["-sleep", "30"] {
            try await Task.sleep(for: .milliseconds(20))
            arguments = Self.arguments(of: state.terminal.process.shellPid)
        }
        XCTAssertEqual(arguments, ["-sleep", "30"])
    }

    /// The argument vector of a running process, read from the kernel.
    private static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let count = buffer.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        // The executable path and its padding come first, then the arguments.
        var fields = buffer[MemoryLayout<Int32>.size..<size].split(separator: 0, omittingEmptySubsequences: true)
        guard !fields.isEmpty else { return nil }
        fields.removeFirst()
        return fields.prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Interactive zsh without startup files, so tests never run the owner's shell configuration.
    nonisolated private static func isolatedShell() -> TerminalShellLaunch {
        TerminalShellLaunch(executable: "/bin/zsh", arguments: ["-f", "-i"], execName: "zsh")
    }

    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCTerminalTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
