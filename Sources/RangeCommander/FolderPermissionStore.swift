import AppKit
import Foundation

enum FolderAccessResult {
    case alreadyGranted
    case granted(URL)
    case cancelled
    case selectedFolderDoesNotContainTarget(URL)
    case selectedFolderMustMatchTarget(URL)
    case failed(String)

    var isGranted: Bool {
        switch self {
        case .alreadyGranted, .granted:
            true
        case .cancelled, .selectedFolderDoesNotContainTarget, .selectedFolderMustMatchTarget, .failed:
            false
        }
    }

    var message: String? {
        switch self {
        case .alreadyGranted, .granted:
            nil
        case .cancelled:
            L10n.string("permission.error.notGranted")
        case .selectedFolderDoesNotContainTarget(let selected):
            L10n.string("permission.error.outsideSelection", selected.path)
        case .selectedFolderMustMatchTarget:
            L10n.string("permission.exactMountRequired")
        case .failed(let message):
            message
        }
    }
}

/// Persists the folders the user explicitly granted to the app.
///
/// macOS TCC cannot be bypassed programmatically. Security-scoped bookmarks
/// do mean that a chosen folder stays available after relaunch, so the user
/// is not asked again for the same folder.
@MainActor
final class FolderPermissionStore {
    static var isAppSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    static var userHomeDirectory: URL {
        if let usersDirectory = FileManager.default
            .urls(for: .userDirectory, in: .localDomainMask)
            .first {
            let hostHome = usersDirectory
                .appendingPathComponent(NSUserName(), isDirectory: true)
                .standardizedFileURL
            if FileManager.default.fileExists(atPath: hostHome.path) {
                return hostHome
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private let defaults: UserDefaults
    private let bookmarksKey = "RangeCommander.folderBookmarks.v1"
    private var bookmarkDataByPath: [String: Data] = [:]
    private struct ActiveRoot: Sendable {
        let url: URL
        let didStartAccessing: Bool
    }

    private var activeRoots: [String: ActiveRoot] = [:]
    private let startAccessing: (URL) -> Bool
    private let stopAccessing: (URL) -> Void
    private let selectFolder: (URL, String?) -> URL?
    private let bookmarkIsLocal: (Data) -> Bool?
    private let resolveBookmark: (Data, URL.BookmarkResolutionOptions) throws -> (URL, Bool)
    private let networkLocation: (URL) -> Bool
    private var promptIsOpen = false

    init(
        defaults: UserDefaults = .standard,
        startAccessing: ((URL) -> Bool)? = nil,
        stopAccessing: ((URL) -> Void)? = nil,
        selectFolder: ((URL, String?) -> URL?)? = nil,
        bookmarkIsLocal: ((Data) -> Bool?)? = nil,
        resolveBookmark: ((Data, URL.BookmarkResolutionOptions) throws -> (URL, Bool))? = nil,
        networkLocation: ((URL) -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.networkLocation = networkLocation ?? MountedVolumeTable.isPossiblyNetwork
        self.startAccessing = startAccessing ?? { $0.startAccessingSecurityScopedResource() }
        self.stopAccessing = stopAccessing ?? { $0.stopAccessingSecurityScopedResource() }
        self.selectFolder = selectFolder ?? { directory, purpose in
            Self.presentFolderPanel(directory: directory, purpose: purpose)
        }
        self.bookmarkIsLocal = bookmarkIsLocal ?? { data in
            // Read stored metadata only; do not ask the mounted volume itself.
            URL.resourceValues(forKeys: [.volumeIsLocalKey], fromBookmarkData: data)?.volumeIsLocal
        }
        self.resolveBookmark = resolveBookmark ?? { data, options in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
            return (url, stale)
        }
        restoreBookmarks()
    }

    deinit {
        var stoppedURLs = Set<URL>()
        for root in activeRoots.values where root.didStartAccessing {
            if stoppedURLs.insert(root.url).inserted {
                stopAccessing(root.url)
            }
        }
    }

    func requestAccess(
        for target: URL,
        purpose: String? = nil,
        requiringExactSelection: Bool = false
    ) -> FolderAccessResult {
        let normalizedTarget = target.standardizedFileURL

        if requiringExactSelection ? coversExactly(normalizedTarget) : covers(normalizedTarget) {
            return .alreadyGranted
        }
        if canReadDirectory(normalizedTarget) {
            if !Self.isAppSandboxed
                || (!requiringExactSelection && !requiresExplicitUserSelection(for: normalizedTarget)) {
                return .alreadyGranted
            }
        }

        guard !promptIsOpen else { return .cancelled }
        promptIsOpen = true
        defer { promptIsOpen = false }

        let selectionStart = requiringExactSelection
            ? normalizedTarget
            : existingAncestor(of: normalizedTarget)
        guard let selectedURL = selectFolder(selectionStart, purpose) else {
            return .cancelled
        }
        let selectedRoot = ResolvedPathContainment.resolved(selectedURL)
        if requiringExactSelection,
           selectedRoot != ResolvedPathContainment.resolved(normalizedTarget) {
            return .selectedFolderMustMatchTarget(selectedRoot)
        }
        guard contains(selectedRoot, normalizedTarget) else {
            return .selectedFolderDoesNotContainTarget(selectedRoot)
        }

        do {
            let bookmark = try selectedRoot.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: [.volumeIsLocalKey],
                relativeTo: nil
            )
            guard activate(bookmarkData: bookmark, originalPath: selectedRoot.path) else {
                return .failed(L10n.string("permission.error.scopeDenied"))
            }
            bookmarkDataByPath[selectedRoot.path] = bookmark
            persistBookmarks()
            return .granted(selectedRoot)
        } catch {
            return .failed(L10n.string("permission.error.save", error.localizedDescription))
        }
    }

    /// Keep the existing permission policy, but perform remote path resolution,
    /// readability and bookmark IO on bounded workers, including after a mount.
    func requestAccessWithoutBlocking(
        for target: URL, purpose: String? = nil, requiringExactSelection: Bool = false
    ) async -> FolderAccessResult {
        guard networkLocation(target) else {
            return requestAccess(for: target, purpose: purpose, requiringExactSelection: requiringExactSelection)
        }
        guard !promptIsOpen else { return .cancelled }
        promptIsOpen = true
        defer { promptIsOpen = false }
        let roots = Array(activeRoots.values)
        let sandboxed = Self.isAppSandboxed
        let work = BoundedFileSystemWork.connections
        do {
            let granted = try await work.run(key: target.path) {
                let resolved = ResolvedPathContainment.resolved(target)
                if roots.contains(where: {
                    ($0.didStartAccessing || !sandboxed) && (requiringExactSelection
                        ? ResolvedPathContainment.resolved($0.url) == resolved
                        : ResolvedPathContainment.contains(resolved, within: $0.url))
                }) { return true }
                guard !sandboxed || !requiringExactSelection else { return false }
                do {
                    _ = try FileManager.default.contentsOfDirectory(at: resolved, includingPropertiesForKeys: [])
                    return true
                } catch { return false }
            }
            if granted { return .alreadyGranted }
            try Task.checkCancellation()
            guard let selected = selectFolder(target, purpose) else { return .cancelled }
            let prepared = try await work.run(key: target.path) { () -> (URL, Data) in
                let root = ResolvedPathContainment.resolved(selected)
                if requiringExactSelection, root != ResolvedPathContainment.resolved(target) {
                    throw RemoteGrantError.invalid(.selectedFolderMustMatchTarget(root))
                }
                guard ResolvedPathContainment.contains(target, within: root) else {
                    throw RemoteGrantError.invalid(.selectedFolderDoesNotContainTarget(root))
                }
                return (root, try root.bookmarkData(options: [.withSecurityScope],
                    includingResourceValuesForKeys: [.volumeIsLocalKey], relativeTo: nil))
            }
            let started = startAccessing(prepared.0)
            guard started || !sandboxed else { return .failed(L10n.string("permission.error.scopeDenied")) }
            if let previous = activeRoots[prepared.0.path], previous.didStartAccessing { stopAccessing(previous.url) }
            activeRoots[prepared.0.path] = ActiveRoot(url: prepared.0, didStartAccessing: started)
            bookmarkDataByPath[prepared.0.path] = prepared.1
            persistBookmarks()
            return .granted(prepared.0)
        } catch let RemoteGrantError.invalid(result) { return result }
        catch is CancellationError { return .cancelled }
        catch { return .failed(error.localizedDescription) }
    }

    private enum RemoteGrantError: Error {
        case invalid(FolderAccessResult)
    }

    func requiresExplicitUserSelection(for target: URL) -> Bool {
        guard Self.isAppSandboxed, let protectedRoot = protectedRoot(containing: target) else {
            return false
        }
        return !activeRoots.values.contains { root in
            (root.didStartAccessing || !Self.isAppSandboxed)
                && contains(root.url, protectedRoot)
        }
    }

    private func restoreBookmarks() {
        guard let data = defaults.data(forKey: bookmarksKey),
              let stored = try? PropertyListDecoder().decode([String: Data].self, from: data) else {
            return
        }

        bookmarkDataByPath = stored
        for (path, bookmarkData) in stored {
            // Unavailable/unknown volumes remain saved for an explicit grant.
            // Never start a remote security scope as a side effect of startup.
            guard bookmarkIsLocal(bookmarkData) == true else { continue }
            _ = activate(bookmarkData: bookmarkData, originalPath: path, passiveRestore: true)
        }
        persistBookmarks()
    }

    private func persistBookmarks() {
        guard let data = try? PropertyListEncoder().encode(bookmarkDataByPath) else { return }
        defaults.set(data, forKey: bookmarksKey)
    }

    private func activate(bookmarkData: Data, originalPath: String, passiveRestore: Bool = false) -> Bool {
        do {
            let options: URL.BookmarkResolutionOptions = passiveRestore
                ? [.withSecurityScope, .withoutMounting, .withoutUI]
                : [.withSecurityScope]
            let (url, isStale) = try resolveBookmark(bookmarkData, options)
            let resolvedURL = ResolvedPathContainment.resolved(url)

            if let existingKey = activeRoots.first(where: { $0.value.url == resolvedURL })?.key,
               let existingRoot = activeRoots[existingKey] {
                if existingKey != originalPath {
                    activeRoots[originalPath] = existingRoot
                    activeRoots.removeValue(forKey: existingKey)
                }
                refreshBookmarkIfNeeded(
                    resolvedURL: resolvedURL,
                    originalPath: originalPath,
                    isStale: isStale
                )
                return existingRoot.didStartAccessing || !Self.isAppSandboxed
            }

            if let previousRoot = activeRoots.removeValue(forKey: originalPath),
               previousRoot.didStartAccessing {
                stopAccessing(previousRoot.url)
            }

            let started = startAccessing(resolvedURL)
            guard started || !Self.isAppSandboxed else {
                if !passiveRestore { bookmarkDataByPath.removeValue(forKey: originalPath) }
                return false
            }
            activeRoots[originalPath] = ActiveRoot(
                url: resolvedURL,
                didStartAccessing: started
            )

            refreshBookmarkIfNeeded(
                resolvedURL: resolvedURL,
                originalPath: originalPath,
                isStale: isStale
            )
            return started || !Self.isAppSandboxed
        } catch {
            if !passiveRestore { bookmarkDataByPath.removeValue(forKey: originalPath) }
            return false
        }
    }

    private func refreshBookmarkIfNeeded(
        resolvedURL: URL,
        originalPath: String,
        isStale: Bool
    ) {
        guard isStale,
              let refreshed = try? resolvedURL.bookmarkData(
                  options: [.withSecurityScope],
                  includingResourceValuesForKeys: [.volumeIsLocalKey],
                  relativeTo: nil
              ) else {
            return
        }

        let refreshedPath = resolvedURL.path
        bookmarkDataByPath[refreshedPath] = refreshed
        if refreshedPath != originalPath {
            bookmarkDataByPath.removeValue(forKey: originalPath)
            if let activeRoot = activeRoots.removeValue(forKey: originalPath) {
                activeRoots[refreshedPath] = activeRoot
            }
        }
    }

    private func covers(_ target: URL) -> Bool {
        activeRoots.values.contains { root in
            (root.didStartAccessing || !Self.isAppSandboxed)
                && contains(root.url, target)
        }
    }

    private func coversExactly(_ target: URL) -> Bool {
        let resolvedTarget = ResolvedPathContainment.resolved(target)
        return activeRoots.values.contains { root in
            (root.didStartAccessing || !Self.isAppSandboxed)
                && ResolvedPathContainment.resolved(root.url) == resolvedTarget
        }
    }

    private func contains(_ root: URL, _ target: URL) -> Bool {
        ResolvedPathContainment.contains(target, within: root)
    }

    private func protectedRoot(containing target: URL) -> URL? {
        let home = Self.userHomeDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let protectedNames = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
        return protectedNames
            .map { home.appendingPathComponent($0, isDirectory: true) }
            .first { contains($0, target) }
    }

    private func canReadDirectory(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            _ = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [],
                options: [.skipsHiddenFiles]
            )
            return true
        } catch {
            return false
        }
    }

    private func existingAncestor(of url: URL) -> URL {
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path), candidate.path != "/" {
            candidate = candidate.deletingLastPathComponent()
        }
        return candidate
    }

    private static func presentFolderPanel(directory: URL, purpose: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = L10n.string("permission.title")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.prompt = L10n.string("permission.prompt")
        panel.message = purpose ?? L10n.string("permission.message")
        panel.directoryURL = directory
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}
