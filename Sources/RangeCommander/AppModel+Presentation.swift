import AppKit

extension AppModel {
    func presentError(_ message: String?) {
        // A failure that matters is shown if the app stays open.
        guard message == nil || !isQuitting else { return }
        errorMessage = message
    }

    /// Tests replace this, so that they never open a real window.
    static var runPrompt: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    /// A cancelled operation must not ask anything. Its question counts as cancelled too.
    static func presentPrompt(_ alert: NSAlert) -> NSApplication.ModalResponse {
        Task.isCancelled ? .cancel : runPrompt(alert)
    }

    /// These two open a system panel, so they answer as cancelled when no question may appear.
    func requestComparisonAccess(_ url: URL, _ purpose: String) -> FolderAccessResult {
        isQuitting || Task.isCancelled ? .cancelled : folderComparisonPermissionRequester(url, purpose)
    }

    func requestFolderAccess(_ url: URL, _ purpose: String?, _ requiresExactSelection: Bool) async -> FolderAccessResult {
        isQuitting ? .cancelled : await folderAccessRequester(url, purpose, requiresExactSelection)
    }
}
