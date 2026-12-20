import AppKit

enum QuitAnswer: Equatable {
    case keepWorking
    /// `mainQueueRuns` is false if the request to quit came from a job on the main queue. No other
    /// main actor job can then run until AppKit returns, so a later reply would never come.
    case quit(mainQueueRuns: Bool)
}

/// Every normal way to quit (the menu, the Dock, logout, the updater or closing the main window)
/// asks this delegate.
@MainActor
final class AppQuitDelegate: NSObject, NSApplicationDelegate {
    private enum State { case idle, asking, finishing, ready }

    private var state = State.idle
    var model: AppModel? {
        didSet { deliverExternalOpens() }
    }
    /// Opened before the main window gave this delegate its model, at launch (#205).
    private var launchExternalOpens: [URL] = []
    private var externalOpenRetry: NSObjectProtocol?

    // Tests replace these, so that they never open a window or quit the test process.
    var hasModalWindow: () -> Bool = { NSApp.modalWindow != nil }
    /// The question names the edited server files whose changes were not uploaded (#219).
    lazy var ask: () -> QuitAnswer = { [unowned self] in
        Self.askUser(keptCopies: self.model?.unuploadedRemoteEditCopies ?? [], operationsRunning: self.hasFileOperations)
    }
    var reply: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var quitAgain: () -> Void = { NSApp.terminate(nil) }
    /// Closing the main window is also a request to quit, so it may be gone when the app stays open.
    var showMainWindow: () -> Void = {}

    /// A Dock drop, Finder's Open With or `open -a` (#205). SwiftUI opens no window for it.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let model else {
            launchExternalOpens += urls
            return
        }
        model.requestExternalOpen(urls, modalWindowOpen: hasModalWindow())
        retryExternalOpensUntilDone()
        // A viewer window may be in front; the folder opens in the main window.
        guard !hasModalWindow() else { return }
        application.windows.first { $0.identifier?.rawValue == "main" && $0.isVisible }?.makeKeyAndOrderFront(nil)
    }

    private func deliverExternalOpens() {
        guard let model, !launchExternalOpens.isEmpty else { return }
        let urls = launchExternalOpens
        launchExternalOpens = []
        model.requestExternalOpen(urls, opensNewTab: true, modalWindowOpen: hasModalWindow())
        retryExternalOpensUntilDone()
    }

    /// A request waits while a sheet or modal window is open. AppKit posts this after every event,
    /// so closing it applies the request.
    private func retryExternalOpensUntilDone() {
        guard externalOpenRetry == nil, model?.resumeExternalOpen(modalWindowOpen: hasModalWindow()) == true else { return }
        externalOpenRetry = NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let token = self.externalOpenRetry else { return }
                if self.model?.resumeExternalOpen(modalWindowOpen: self.hasModalWindow()) != true {
                    NotificationCenter.default.removeObserver(token)
                    self.externalOpenRetry = nil
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { shouldTerminate() }

    func applicationWillTerminate(_ notification: Notification) {
        model?.discardRemoteViewerFiles()
        model?.discardRemoteEditCopiesForQuit()
        model?.discardNestedArchiveFiles()
        model?.cancelAllFolderSizeCalculations()
    }

    func shouldTerminate() -> NSApplication.TerminateReply {
        switch state {
        case .ready: return .terminateNow
        case .asking, .finishing: return .terminateCancel
        case .idle: break
        }
        // Changes saved in a copy of a server file and not uploaded also ask first (#219).
        guard let model, hasFileOperations || !model.unuploadedRemoteEditCopies.isEmpty else { return .terminateNow }
        // AppKit asks even while some modal windows are open, such as Open panels. The window can
        // block the main actor, so the user has to close it first. Nothing is cancelled.
        guard !hasModalWindow() else { return .terminateCancel }

        state = .asking
        model.quitFailures = []
        guard case .quit(let mainQueueRuns) = ask() else {
            model.quitFailures = nil
            state = .idle
            showMainWindow()
            return .terminateCancel
        }
        // Operations could end or start while the dialog was open, so only the current state counts.
        model.cancelFileChangesForQuit()
        guard model.hasRunningFileChange else { return finish(model) ? .terminateNow : .terminateCancel }
        state = .finishing
        Task { @MainActor in
            await model.waitForFileChanges()
            let canQuit = finish(model)
            if mainQueueRuns {
                reply(canQuit)
            } else if canQuit {
                quitAgain()
                // This returns only if AppKit refuses to quit, for example because of an open sheet.
                state = .idle
                model.stayOpen()
            }
        }
        return mainQueueRuns ? .terminateLater : .terminateCancel
    }

    private func finish(_ model: AppModel) -> Bool {
        let canQuit = model.finishQuit()
        state = canQuit ? .ready : .idle
        if !canQuit { showMainWindow() }
        return canQuit
    }

    private var hasFileOperations: Bool {
        guard let model else { return false }
        return model.hasRunningFileChange || !model.queuedFileOperations.isEmpty
    }

    /// Enter keeps working. Escape does nothing, and the destructive button has no shortcut.
    /// `keptCopies`: edited server files whose changes were not uploaded; they stay on disk (#219).
    static func makeAlert(keptCopies: [String] = [], operationsRunning: Bool = true) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let copies = keptCopies.joined(separator: "\n")
        if operationsRunning {
            alert.messageText = L10n.string("quit.title")
            alert.informativeText = L10n.string("quit.message")
                + (keptCopies.isEmpty ? "" : "\n\n" + L10n.string("quit.remoteEdits.extra", copies))
        } else {
            alert.messageText = L10n.string("quit.remoteEdits.title")
            alert.informativeText = L10n.string("quit.remoteEdits.message", copies)
        }
        alert.addButton(withTitle: L10n.string("quit.keepWorking"))
        let quit = alert.addButton(withTitle: L10n.string(operationsRunning ? "quit.cancelAndQuit" : "quit.remoteEdits.quit"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        return alert
    }

    private static func askUser(keptCopies: [String], operationsRunning: Bool) -> QuitAnswer {
        final class Probe { var hasRun = false }
        let probe = Probe()
        DispatchQueue.main.async { probe.hasRun = true }
        NSApp.activate()
        let alert = makeAlert(keptCopies: keptCopies, operationsRunning: operationsRunning)
        guard AppModel.presentPrompt(alert) == .alertSecondButtonReturn else { return .keepWorking }
        return .quit(mainQueueRuns: probe.hasRun)
    }
}

extension AppModel {
    /// Every task that can be changing files. A task stays here until its change has really ended,
    /// including its rollback.
    private var runningFileChanges: [Task<Void, Never>] {
        [fileOperationTask, archiveTask, permanentDeleteTask, ftpMutationTask, activePermissionEditor?.operation,
         finderTagsTask, mirrorRecoveryTask, renameTask].compactMap { $0 } + remoteEditUploadTasks
    }

    var hasRunningFileChange: Bool { !runningFileChanges.isEmpty }

    /// Stops new changes and cancels those that can be cancelled safely. The rest has to finish:
    /// permanent deletion, Finder tags, mirror recovery, a new or renamed remote item, a local
    /// rename that has started, and Undo, because its history is only in memory and nothing could
    /// complete it later.
    func cancelFileChangesForQuit() {
        isQuitting = true
        cancelPermanentDeletePreparation()
        cancelPermanentDeleteConfirmation()
        // A local rename stops only before its first change.
        renameWorker?.cancel()
        activePermissionEditor?.cancel()
        if canCancelFTPMutation { ftpMutationTask?.cancel() }
        // An edited copy stays on disk whatever its upload's end (#219).
        cancelRemoteEditsForQuit()
        if mutationState?.progress.kind != .undo { cancelMutation() }
    }

    /// Nothing new can start any more. Each task also includes the code that follows its change.
    func waitForFileChanges() async {
        for task in runningFileChanges { await task.value }
    }

    /// Remembers a failure since the dialog opened, unless nothing incomplete can be left behind.
    /// Unknown errors are not considered safe.
    func recordQuitFailure(_ error: Error, message: String? = nil) {
        let isSafe: Bool
        if let failure = error as? LocalCopyExecutionFailure {
            isSafe = failure.disposition == .clean
        } else {
            isSafe = CompletedTransferOutcome.resolve(error: error, isCancelling: false) == .cancelled
                || (error as? FTPConnectionError) == .cancelled
                || (error as? RemoteCopyExecutionFailure)?.wasCancelled == true
        }
        if !isSafe { recordQuitFailure(message ?? error.localizedDescription) }
    }

    func recordQuitFailure(_ message: String) {
        quitFailures?.append(message)
    }

    /// Returns false if something failed. The app then stays open and shows the failures.
    func finishQuit() -> Bool {
        let failures = quitFailures ?? []
        quitFailures = nil
        guard !failures.isEmpty else { return true }
        stayOpen()
        presentError(L10n.string("quit.stayedOpen", failures.joined(separator: "\n\n")))
        return false
    }

    /// Operations can start again, but the queue waits until the user continues it.
    func stayOpen() {
        isQuitting = false
        if !queuedFileOperations.isEmpty { isFileOperationQueuePaused = true }
    }
}
