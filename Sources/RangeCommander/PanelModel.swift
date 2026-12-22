import Foundation
import CoreFoundation
import AppKit
import Darwin
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// An edit request is meaningful only within the panel that issued it.
struct PanelPathEditSignal: Equatable {
    let panelID: UUID
    let requestID: UUID

    func requestsEditing(after previous: Self) -> Bool {
        panelID == previous.panelID && requestID != previous.requestID
    }
}

/// A file list that can hold a focus request until it is in a window.
@MainActor
protocol WindowAwaitingList: NSView {
    var onNextWindow: (() -> Void)? { get set }
}

extension WindowAwaitingList {
    func runOnNextWindow() {
        guard window != nil, let action = onNextWindow else { return }
        onNextWindow = nil
        action()
    }
}

struct TableFocusRequest: Equatable {
    private let id = UUID()
    let yieldsToOtherInput: Bool
    var isInitial = false
    var isPanelActive: @MainActor () -> Bool = { true }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    @MainActor
    func scheduleFocus(on list: NSView, firstListUpdate: Bool = false) {
        DispatchQueue.main.async { [weak list] in
            guard let list else { return }
            guard let window = list.window else {
                // A tab or view chosen from the menu asks before SwiftUI puts its new list in the
                // window. Keep the request until then; another input may take the focus meanwhile.
                (list as? WindowAwaitingList)?.onNextWindow = { [weak list] in
                    guard let list else { return }
                    scheduleFocus(on: list, firstListUpdate: true)
                }
                return
            }
            if firstListUpdate || yieldsToOtherInput {
                guard isPanelActive(), !AppShortcuts.otherInputHasFocus(in: window) else { return }
            }
            window.makeFirstResponder(list)
        }
    }
}

enum PanelNavigationAddress: Equatable, Sendable {
    case directory(URL)
    case archive(URL, [String])

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.directory(left), .directory(right)):
            if left.isFileURL && right.isFileURL { return left.standardizedFileURL.path == right.standardizedFileURL.path }
            return left == right
        case let (.archive(left, leftPath), .archive(right, rightPath)):
            return left.standardizedFileURL.path == right.standardizedFileURL.path && leftPath == rightPath
        default: return false
        }
    }

    var directoryURL: URL {
        switch self {
        case .directory(let url): url
        case .archive(let url, _): url.deletingLastPathComponent()
        }
    }
    var localDirectoryURL: URL? {
        guard case .directory(let url) = self, url.isFileURL else { return nil }
        return url
    }
    var path: String {
        switch self {
        case .directory(let url): url.path
        case .archive(let url, let components): url.path + (components.isEmpty ? "" : "/" + components.joined(separator: "/"))
        }
    }
}

/// VoiceOver's names for the two file lists.
enum PanelAccessibility {
    /// The side, the folder and the active state are all in the label: VoiceOver always reads a
    /// table's label when it reaches it, but does not read a table's value.
    static func label(panelID: PanelID, location: String, isActive: Bool, locale: Locale = .current) -> String {
        let key = switch (panelID, isActive) {
        case (.left, true): "panel.accessibility.leftActive"
        case (.left, false): "panel.accessibility.leftInactive"
        case (.right, true): "panel.accessibility.rightActive"
        case (.right, false): "panel.accessibility.rightInactive"
        }
        return L10n.string(key, locale: locale, location)
    }

    /// Asks VoiceOver to speak without moving its cursor.
    @MainActor
    static func announce(_ text: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app.mainWindow ?? app, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }
}

enum PanelPathRoot {
    /// The startup volume's name, read once on first use. Views ask for it on every render,
    /// which must not read the disk each time (#187).
    static let startupVolumeName: String = {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey, .volumeLocalizedNameKey])
        return startupVolumeName(name: values?.volumeName, localizedName: values?.volumeLocalizedName)
    }()

    /// The same name as the volume bar shows; "Macintosh HD" only when the system gave none.
    static func startupVolumeName(name: String?, localizedName: String?) -> String {
        [name, localizedName].compactMap { $0 }.first { !$0.isEmpty } ?? "Macintosh HD"
    }

    static func local(for path: String, startupVolumeName: String = startupVolumeName) -> (path: String, title: String) {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        if parts.count >= 3 && parts[1] == "Volumes" {
            return ("/Volumes/" + parts[2], parts[2])
        }
        return ("/", startupVolumeName)
    }
}

struct PanelArchiveBreadcrumb {
    let title: String
    let address: PanelNavigationAddress
}

// Coalesce filesystem bursts before reloading a panel.
struct DirectoryRefreshPolicy {
    static let debounceInterval: TimeInterval = 0.25

    static func mayApply(observing: Bool, loading: Bool, localListing: Bool,
                         requestedDirectory: URL, currentDirectory: URL,
                         requestedGeneration: Int, currentGeneration: Int) -> Bool {
        observing && !loading && localListing && requestedDirectory == currentDirectory
            && requestedGeneration == currentGeneration
    }
}

final class DirectoryChangeObserver {
    private let openDirectory: @Sendable (URL) -> Int32
    private var openingTask: Task<Void, Never>?
    private var generation = UUID()

    init(openDirectory: @escaping @Sendable (URL) -> Int32 = { directory in
        guard let mounts = try? MountedVolumeTable.read(),
              let volume = mounts.filter({ PanelModel.isInsideVolume(directory, volume: $0.url) })
                .max(by: { $0.url.path.count < $1.url.path.count }), volume.isLocal else { return -1 }
        return open(directory.path, O_EVTONLY)
    }) {
        self.openDirectory = openDirectory
    }
    private var source: DispatchSourceFileSystemObject?
    // Read-only readiness seam for tests of asynchronous observer installation.
    var isWatching: Bool { source != nil }
    private var pending: DispatchWorkItem?

    func watch(_ directory: URL, onChange: @escaping () -> Void) {
        stop()
        let request = generation
        let openDirectory = self.openDirectory
        let started = ContinuousClock.now
        openingTask = Task { @MainActor [weak self] in
            // A macOS privacy prompt can block open() for as long as the user takes to
            // answer it. Wait for the descriptor, then use or close it below.
            guard let descriptor = try? await BoundedFileSystemWork.observers.run(
                waitForCompletion: true,
                operation: { openDirectory(directory) }
            ) else { return }
            guard let self, self.generation == request, !Task.isCancelled else {
                if descriptor >= 0 { close(descriptor) }
                return
            }
            guard descriptor >= 0 else { return }
            self.install(descriptor, onChange: onChange)
            // Changes made during a long wait were not observed.
            if started.duration(to: .now) >= .seconds(1) { onChange() }
        }
    }

    private func install(_ descriptor: Int32, onChange: @escaping () -> Void) {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.pending?.cancel()
            let work = DispatchWorkItem(block: onChange)
            self?.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + DirectoryRefreshPolicy.debounceInterval, execute: work)
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
    }

    func stop() {
        generation = UUID()
        openingTask?.cancel()
        openingTask = nil
        pending?.cancel()
        pending = nil
        source?.cancel()
        source = nil
    }

    deinit { stop() }
}

enum PanelViewMode: String, Codable, Sendable {
    case list, icons
}

/// How Select by Mask combines its matches with the current selection (#204).
enum SelectionMaskMode: Sendable {
    case replace, add, remove
}

@MainActor
@Observable
final class PanelModel {
    let id = UUID()
    private(set) var viewMode: PanelViewMode = .list

    var usesIconGrid: Bool {
        viewMode == .icons && !isBrowsingArchive && !isRemoteReadOnly
            && !MountedVolumeTable.isPossiblyNetwork(directory)
    }

    func setViewMode(_ mode: PanelViewMode) {
        guard viewMode != mode else { return }
        viewMode = mode
        onSessionStateChange?()
        requestTableFocus()
    }
    var directory: URL {
        // Leaving a folder stops its size calculation and forgets its sizes (#206).
        didSet { if oldValue != directory { folderSizeScanner.discard() } }
    }
    var pathText: String
    private(set) var pathEditRequest = UUID()
    var pathEditSignal: PanelPathEditSignal {
        PanelPathEditSignal(panelID: id, requestID: pathEditRequest)
    }
    private(set) var entries: [FileEntry] = [] {
        didSet {
            let ids = Set(entries.map(\.id))
            selection.formIntersection(ids)
            folderSizeScanner.retain(ids)
            updateQuickSearchPreview()
        }
    }
    /// Calculated folder sizes by entry ID (#206). Kept only while the panel shows this folder;
    /// never saved.
    private(set) var folderSizes: [String: FolderSizeColumnValue] = [:]
    @ObservationIgnored let folderSizeScanner = FolderSizeColumnScanner()
    @ObservationIgnored private var entryIDToSelectAfterLoad: String?
    /// Going up selects the folder just left once the listing of that load arrives (#202).
    @ObservationIgnored private var parentReturnSelection: (loadGeneration: Int, name: String)?
    /// Changes when the list should scroll to its selection.
    private(set) var revealSelectionRequest = UUID()
    @ObservationIgnored private var temporarilyVisibleCreatedHiddenPaths = Set<String>()
    private(set) var archiveBrowser: ArchiveBrowserModel? {
        didSet {
            guard archiveBrowser !== oldValue else { return }
            if archiveBrowser != nil {
                folderSizeScanner.discard()
            } else if viewMode == .icons {
                // The grid consumes the current request on its first update, before onChange.
                // Do not replay an explicit request that belonged to the archive.
                requestTableFocus(yieldingToOtherInput: true)
            }
            for observer in archiveBrowserObservers.values { observer(archiveBrowser) }
        }
    }
    @ObservationIgnored private var archiveBrowserObservers: [UUID: (ArchiveBrowserModel?) -> Void] = [:]

    func observeArchiveBrowserChanges(_ handler: @escaping (ArchiveBrowserModel?) -> Void) -> () -> Void {
        let token = UUID()
        archiveBrowserObservers[token] = handler
        handler(archiveBrowser)
        return { [weak self] in self?.archiveBrowserObservers.removeValue(forKey: token) }
    }

    var archiveSelection: Set<String> = []
    var selection: Set<String> = []
    private(set) var parentRowSelected = false
    private(set) var permissionTarget: URL?
    private(set) var loadError: String?

    var needsTrashFullDiskAccess: Bool {
        guard loadError != nil, let target = permissionTarget,
              let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return false }
        return target.standardizedFileURL == trash.standardizedFileURL
    }
    private(set) var isLoading = false
    private(set) var isRemoteReadOnly = false
    private(set) var remoteLabel: String?
    /// Server items in the loaded FTP or SFTP folder that could not be listed.
    private(set) var skippedRemoteEntryCount = 0
    private var ambiguousRemoteEntryCount = 0
    private(set) var sortOrder = FileSortOrder.nameAscending
    private(set) var archiveSortOrder = FileSortOrder.nameAscending
    private(set) var isQuickSearchPresented = false
    private(set) var showHiddenLocalFiles: Bool
    private(set) var quickSearchFocusRequest = 0
    /// False when the filter opened because the user typed in the list: the field then keeps
    /// those letters unselected so the next letter follows them.
    private(set) var quickSearchFocusSelectsText = true
    var quickSearchQuery = "" {
        didSet {
            if quickSearchQuery.unicodeScalars.count > 256 {
                quickSearchQuery = String(String.UnicodeScalarView(quickSearchQuery.unicodeScalars.prefix(256)))
                return
            }
            // Filtering changes visibility and preview, never committed selection.
            if !quickSearchQuery.isEmpty { parentRowSelected = false }
            updateQuickSearchPreview()
        }
    }
    private(set) var quickSearchPreviewID: String?
    /// Speaks the live filter's highlighted name; tests record it instead.
    @ObservationIgnored var quickSearchAnnouncer: (String) -> Void = { PanelAccessibility.announce($0) }
    @ObservationIgnored private var announcedQuickSearchPreviewID: String?
    private(set) var locationFocusResetRequest = UUID()
    @ObservationIgnored var isPanelActive: @MainActor () -> Bool = { true }
    private(set) var tableFocusRequest = TableFocusRequest(yieldsToOtherInput: false, isInitial: true)
    func requestTableFocus(yieldingToOtherInput: Bool = false) {
        tableFocusRequest = TableFocusRequest(yieldsToOtherInput: yieldingToOtherInput, isPanelActive: isPanelActive)
    }

    @ObservationIgnored var onSessionStateChange: (() -> Void)?

    private(set) var finderTagRevision = UUID()
    func invalidateFinderTags() { finderTagRevision = UUID() }

    private let reader: DirectoryReader
    private let listingTimeout: TimeInterval
    @ObservationIgnored private var showsExtendedFileMetadata = false

    func setShowsExtendedFileMetadata(_ shown: Bool) {
        guard showsExtendedFileMetadata != shown else { return }
        showsExtendedFileMetadata = shown
        if shown, !isRemoteReadOnly, !isBrowsingArchive { load() }
    }
    private let directoryObserver: DirectoryChangeObserver
    @ObservationIgnored private var automaticRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var silentCatchUpRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var observesDirectory = false
    var isObservingDirectory: Bool { directoryObserver.isWatching }

    func startObservingDirectory() {
        observesDirectory = true
        updateDirectoryObservation()
        refreshAutomatically()
    }

    func stopObservingDirectory() {
        observesDirectory = false
        directoryObserver.stop()
        automaticRefreshTask?.cancel()
    }

    func updateDirectoryObservation() {
        directoryObserver.stop()
        automaticRefreshTask?.cancel()
        guard observesDirectory, !isBrowsingArchive, !isFTPRemote, !isSFTPRemote,
              directory.isFileURL else { return }
        directoryObserver.watch(directory) { [weak self] in
            self?.refreshAutomatically()
        }
    }

    func refreshAutomatically() {
        refreshLocalListingSilently(requiresObservation: true)
    }

    /// Re-reads the local folder without entering `isLoading` or clearing an unrelated
    /// navigation/archive error (used by directory observation and to catch up a plain
    /// local refresh superseded by a failed or cancelled archive open).
    private func refreshLocalListingSilently(requiresObservation: Bool = false) {
        guard !requiresObservation || observesDirectory,
              !isBrowsingArchive, !isFTPRemote, !isSFTPRemote, directory.isFileURL else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            while self.isLoading {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
            }
            let target = self.directory
            let generation = self.loadGeneration
            let sortOrder = self.sortOrder
            let includeExtendedMetadata = self.showsExtendedFileMetadata || sortOrder.key.needsExtendedMetadata
            let showHidden = self.showHiddenLocalFiles
            let hiddenPaths = self.temporarilyVisibleCreatedHiddenPaths
            let root = self.remoteRoot
            let reader = self.reader
            let loaded = try? await BoundedFileSystemWork.directories(for: target).run(timeout: self.listingTimeout) {
                try reader.read(target, showHidden: showHidden, sortOrder: sortOrder,
                                containmentRoot: root, visibleHiddenItemPaths: hiddenPaths,
                                includeExtendedMetadata: includeExtendedMetadata)
            }
            guard !Task.isCancelled,
                  DirectoryRefreshPolicy.mayApply(
                    observing: !requiresObservation || self.observesDirectory, loading: self.isLoading,
                    localListing: !self.isBrowsingArchive && !self.isFTPRemote && !self.isSFTPRemote,
                    requestedDirectory: target, currentDirectory: self.directory,
                    requestedGeneration: generation, currentGeneration: self.loadGeneration),
                  self.sortOrder == sortOrder, self.showHiddenLocalFiles == showHidden,
                  self.temporarilyVisibleCreatedHiddenPaths == hiddenPaths,
                  let loaded else { return }
            let ordered = self.inFolderSizeOrder(loaded)
            if self.entries != ordered { self.entries = ordered }
            self.invalidateFinderTags()
            self.clearListingTimeoutError()
        }
        if requiresObservation {
            automaticRefreshTask?.cancel()
            automaticRefreshTask = task
        } else {
            silentCatchUpRefreshTask?.cancel()
            silentCatchUpRefreshTask = task
        }
    }

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The SFTP listing that `loadTask` runs, if any (#217).
    @ObservationIgnored private var sftpListingTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    /// Set only while the current folder's own listing has timed out.
    @ObservationIgnored private var listingTimeoutError: String?
    @ObservationIgnored private var pendingFallback: NavigationFallback?
    @ObservationIgnored private var restoreFallback: RestoredFolderFallback?
    /// True only while `isLoading` is a plain refresh of the local folder already shown
    /// (no navigation fallback, not part of session restore, not remote).
    @ObservationIgnored private var isLoadingPlainLocalRefresh = false
    private var remoteRoot: URL?
    var breadcrumbRootPath: String? { isRemoteReadOnly ? remoteRoot?.path : nil }
    var permanentDeletionRemoteRoot: URL? { remoteRoot }

    func requestPathEditing() {
        pathEditRequest = UUID()
    }
    private var ftpLocation: RemoteLocation?
    @ObservationIgnored private var ftpSession: RemoteSession?
    @ObservationIgnored private var ftpService: FTPConnectionService?
    private(set) var smbLocation: RemoteLocation?
    private var sftpLocation: RemoteLocation?
    @ObservationIgnored private(set) var sftpUsername: String?
    private var sftpService: SFTPConnectionService?
    private(set) var isSFTPConnected = false
    @ObservationIgnored private var localStateBeforeRemote: LocalState?
    /// Entries kept per tab and direction; older ones are dropped.
    static let historyLimit = 50
    private var backHistory: [PanelNavigationAddress] = []
    private var forwardHistory: [PanelNavigationAddress] = []

    struct NestedArchiveExtractionProgress: Equatable, Sendable {
        let name: String
        var extractedBytes: UInt64
        let totalBytes: UInt64
    }

    private final class ArchiveStackFrame {
        let browser: ArchiveBrowserModel
        /// Logical path components from the outer archive root up to this archive's root.
        /// Empty for level 1 (the outer real archive on disk).
        let displayPrefixComponents: [String]
        /// Opaque item key inside the parent archive that opened this level; nil for level 1.
        let parentMemberPath: String?
        /// Parent archive's folder components when this level was entered; nil for level 1.
        let parentDirectoryComponents: [String]?
        /// Private temporary copy backing this nested level; nil for level 1.
        let copy: NestedArchiveCopy?

        init(
            browser: ArchiveBrowserModel,
            displayPrefixComponents: [String],
            parentMemberPath: String?,
            parentDirectoryComponents: [String]?,
            copy: NestedArchiveCopy?
        ) {
            self.browser = browser
            self.displayPrefixComponents = displayPrefixComponents
            self.parentMemberPath = parentMemberPath
            self.parentDirectoryComponents = parentDirectoryComponents
            self.copy = copy
        }
    }

    private final class NestedExtractionProgressThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var last: TimeInterval = 0

        func admits() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            return lock.withLock {
                guard now - last >= 0.05 else { return false }
                last = now
                return true
            }
        }
    }

    private struct NavigationFallback {
        let directory: URL
        let pathText: String
        let entries: [FileEntry]
        let selection: Set<String>
        let archiveSelection: Set<String>
        let parentSelected: Bool
        let address: PanelNavigationAddress
        let archiveBrowser: ArchiveBrowserModel?
        let archiveStack: [ArchiveStackFrame]
        let backHistory: [PanelNavigationAddress]
        let forwardHistory: [PanelNavigationAddress]
    }

    private struct LocalState {
        let directory: URL
        let pathText: String
        let entries: [FileEntry]
        let selection: Set<String>
        let backHistory: [PanelNavigationAddress]
        let forwardHistory: [PanelNavigationAddress]
    }

    init(
        directory: URL,
        sortOrder: FileSortOrder = .nameAscending,
        viewMode: PanelViewMode = .list,
        backHistory: [URL] = [],
        forwardHistory: [URL] = [],
        showHiddenLocalFiles: Bool = false,
        restoreFallback: RestoredFolderFallback? = nil,
        reader: DirectoryReader = DirectoryReader(),
        listingTimeout: TimeInterval = 8,
        directoryObserver: DirectoryChangeObserver = DirectoryChangeObserver()
    ) {
        self.reader = reader
        self.listingTimeout = listingTimeout
        self.directoryObserver = directoryObserver
        let normalized = directory.standardizedFileURL
        self.directory = normalized
        self.pathText = normalized.path
        self.sortOrder = sortOrder
        self.viewMode = viewMode
        self.showHiddenLocalFiles = showHiddenLocalFiles
        self.restoreFallback = restoreFallback
        self.backHistory = Self.localHistory(backHistory).suffix(Self.historyLimit).map(PanelNavigationAddress.directory)
        self.forwardHistory = Self.localHistory(forwardHistory).suffix(Self.historyLimit).map(PanelNavigationAddress.directory)
        folderSizeScanner.onPublish = { [weak self] values, runEnded in
            self?.publishFolderSizes(values, runEnded: runEnded)
        }
        load()
    }

    private static func localHistory(_ history: [URL]) -> [URL] {
        history.compactMap { url in
            guard url.isFileURL, url.path.hasPrefix("/") else { return nil }
            return url.standardizedFileURL
        }
    }

    deinit {
        loadTask?.cancel()
        automaticRefreshTask?.cancel()
        silentCatchUpRefreshTask?.cancel()
        nestedExtractionCancellation?.cancel()
        nestedExtractionWorker?.cancel()
        nestedExtractionTask?.cancel()
        nestedExtractionFile?.discard(includingPartialDownloads: true)
        for frame in archiveStack { frame.copy?.requestDiscard() }
        if let pending = pendingArchiveNavigation {
            pending.pendingFrame?.copy?.requestDiscard()
            for frame in pending.fallback.archiveStack { frame.copy?.requestDiscard() }
        }
        if let fallback = pendingFallback {
            for frame in fallback.archiveStack { frame.copy?.requestDiscard() }
        }
    }

    var selectedEntries: [FileEntry] {
        visibleEntries.filter { selection.contains($0.id) }
    }

    var selectedURLs: [URL] { selectedEntries.map(\.url) }

    /// Maximum nesting depth of open archives (level 1 = outer real archive on disk, #224).
    static let defaultMaxArchiveDepth = 5
    @ObservationIgnored var maxArchiveDepth: Int = PanelModel.defaultMaxArchiveDepth
    @ObservationIgnored var nestedArchiveDirectory: URL = RemoteViewerFile.nestedArchiveDefaultRoot
    typealias NestedArchiveMemberExtractor = @Sendable (
        _ archiveURL: URL,
        _ memberPath: String,
        _ expectedIdentity: ArchiveIndex.SourceIdentity?,
        _ cachedIndex: ArchiveIndex?,
        _ directory: URL,
        _ cancellation: ArchiveScanCancellation?,
        _ progress: (@Sendable (UInt64) -> Void)?
    ) throws -> ArchiveIndex.ViewerMemberExtractionResult
    @ObservationIgnored var nestedArchiveMemberExtractor: NestedArchiveMemberExtractor = {
        archiveURL, memberPath, expectedIdentity, cachedIndex, directory, cancellation, progress in
        try ArchiveIndex.extractMemberForViewer(
            archiveURL: archiveURL,
            memberPath: memberPath,
            expectedIdentity: expectedIdentity,
            cachedIndex: cachedIndex,
            into: directory,
            cancellation: cancellation,
            progress: progress
        )
    }
    private(set) var nestedExtractionProgress: NestedArchiveExtractionProgress?
    var isExtractingNestedArchive: Bool { nestedExtractionProgress != nil }
    @ObservationIgnored private var archiveStack: [ArchiveStackFrame] = []
    @ObservationIgnored private var nestedExtractionTask: Task<Void, Never>?
    @ObservationIgnored private var nestedExtractionWorker: Task<URL, Error>?
    @ObservationIgnored private var nestedExtractionCancellation: ArchiveScanCancellation?
    @ObservationIgnored private var nestedExtractionFile: RemoteViewerFile?
    @ObservationIgnored private var nestedExtractionToken = UUID()
    @ObservationIgnored private var isApplyingPanelArchiveNavigation = false

    /// Number of currently open archive levels (0 = local folder, 1 = outer archive, 2+ = nested).
    var archiveDepth: Int { archiveStack.count }
    var outerArchiveURL: URL? { archiveStack.first?.browser.archiveURL }
    var currentArchiveRootDisplayURL: URL? {
        guard let outer = outerArchiveURL, let top = archiveStack.last else { return archiveBrowser?.archiveURL }
        return top.displayPrefixComponents.reduce(outer) { $0.appendingPathComponent($1) }
    }
    /// The name of the innermost archive the panel shows, also while it is still opening.
    /// A nested archive is read from a temporary copy, so its name comes from its member path.
    /// Reads the observed `archiveBrowser`, which changes whenever the shown archive does.
    var currentArchiveDisplayName: String? {
        guard let browser = archiveBrowser else { return nil }
        if let top = archiveStack.last, top.browser === browser {
            return currentArchiveRootDisplayURL?.lastPathComponent
        }
        if let frame = pendingArchiveNavigation?.pendingFrame, frame.browser === browser,
           let name = frame.displayPrefixComponents.last {
            return name
        }
        return browser.archiveURL.lastPathComponent
    }

    func nestedArchiveCopy(for url: URL) -> NestedArchiveCopy? {
        let target = url.standardizedFileURL.path
        for frame in archiveStack.reversed() {
            if let copy = frame.copy, copy.archiveURL.path == target { return copy }
        }
        if let pending = pendingArchiveNavigation?.pendingFrame?.copy, pending.archiveURL.path == target {
            return pending
        }
        if let fallback = pendingFallback {
            for frame in fallback.archiveStack.reversed() {
                if let copy = frame.copy, copy.archiveURL.path == target { return copy }
            }
        }
        return nil
    }

    func setArchiveLoadError(_ message: String) {
        loadError = message
    }

    private(set) var archiveNavigationAddress: PanelNavigationAddress?
    @ObservationIgnored private var pendingArchiveNavigation: (
        fallback: NavigationFallback,
        target: PanelNavigationAddress,
        direction: ArchiveNavigationDirection,
        pendingFrame: ArchiveStackFrame?,
        supersededPlainRefresh: Bool
    )?
    private enum ArchiveNavigationDirection { case new, back(Int), forward(Int) }
    var currentNavigationAddress: PanelNavigationAddress { archiveNavigationAddress ?? .directory(directory) }

    var archiveBreadcrumbs: [PanelArchiveBreadcrumb] {
        guard let address = archiveNavigationAddress,
              case .archive(let url, let components) = address else { return [] }
        let parent = url.deletingLastPathComponent()
        let root = PanelPathRoot.local(for: parent.path)
        var result = [PanelArchiveBreadcrumb(title: root.title, address: .directory(URL(fileURLWithPath: root.path)))]
        var folder = URL(fileURLWithPath: root.path)
        for component in parent.pathComponents.dropFirst(folder.pathComponents.count) {
            folder.appendPathComponent(component, isDirectory: true)
            result.append(PanelArchiveBreadcrumb(title: component, address: .directory(folder)))
        }
        result.append(PanelArchiveBreadcrumb(title: url.lastPathComponent, address: .archive(url, [])))
        for (index, component) in components.enumerated() {
            result.append(PanelArchiveBreadcrumb(title: component, address: .archive(url, Array(components.prefix(index + 1)))))
        }
        return result
    }

    var isBrowsingArchive: Bool { archiveBrowser != nil }

    nonisolated static func isInsideVolume(_ directory: URL, volume: URL) -> Bool {
        let root = volume.standardizedFileURL.path
        let current = directory.standardizedFileURL.path
        return current == root || current.isPath(below: root)
    }

    func handleUnmount(of volume: URL) {
        guard !isFTPRemote, !isSFTPRemote else { return }
        let root = volume.standardizedFileURL.path
        guard Self.isInsideVolume(directory, volume: volume) else { return }
        _ = cancelNestedExtraction()
        dismissAndDiscardFrames(archiveStack)
        archiveStack.removeAll()
        if let pending = pendingArchiveNavigation {
            archiveBrowser?.dismiss()
            pending.pendingFrame?.copy?.requestDiscard()
            dismissAndDiscardFrames(pending.fallback.archiveStack)
            pendingArchiveNavigation = nil
        }
        if let fallback = pendingFallback {
            dismissAndDiscardFrames(fallback.archiveStack)
        }
        // Never restore an unavailable mount as a navigation fallback.
        cancelLoading()
        detachArchiveForLocalNavigation()
        detachRemote()
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        backHistory.removeAll { $0.path == root || $0.path.isPath(below: root) }
        forwardHistory.removeAll { $0.path == root || $0.path.isPath(below: root) }
        directory = FolderPermissionStore.userHomeDirectory.standardizedFileURL
        pathText = directory.path
        entries = []
        selection.removeAll()
        parentRowSelected = false
        load()
    }

    func closeArchivesForTabClose() {
        _ = cancelNestedExtraction()
        if let pending = pendingArchiveNavigation {
            archiveBrowser?.dismiss()
            pending.pendingFrame?.copy?.requestDiscard()
            dismissAndDiscardFrames(pending.fallback.archiveStack)
            pendingArchiveNavigation = nil
        }
        if let fallback = pendingFallback {
            dismissAndDiscardFrames(fallback.archiveStack)
            pendingFallback = nil
        }
        dismissAndDiscardFrames(archiveStack)
        archiveStack.removeAll()
        detachArchiveForLocalNavigation()
    }

    func discardNestedArchiveCopiesForQuit() {
        _ = cancelNestedExtraction()
        if let pending = pendingArchiveNavigation {
            archiveBrowser?.dismiss()
            pending.pendingFrame?.copy?.discardForQuit()
            for frame in pending.fallback.archiveStack {
                frame.browser.dismiss()
                frame.copy?.discardForQuit()
            }
            pendingArchiveNavigation = nil
        }
        if let fallback = pendingFallback {
            for frame in fallback.archiveStack {
                frame.browser.dismiss()
                frame.copy?.discardForQuit()
            }
            pendingFallback = nil
        }
        for frame in archiveStack {
            frame.browser.dismiss()
            frame.copy?.discardForQuit()
        }
        archiveStack.removeAll()
        detachArchiveForLocalNavigation()
    }

    private func dismissAndDiscardFrames(_ frames: [ArchiveStackFrame], keeping keptBrowser: ArchiveBrowserModel? = nil) {
        for frame in frames where frame.browser !== keptBrowser {
            frame.browser.dismiss()
            frame.copy?.requestDiscard()
        }
    }

    private func pruneNestedHistory(outerURL: URL, removedPrefixes: [[String]]) {
        let nonEmpty = removedPrefixes.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let outerPath = outerURL.standardizedFileURL.path
        func isRemoved(_ address: PanelNavigationAddress) -> Bool {
            guard case .archive(let url, let components) = address,
                  url.standardizedFileURL.path == outerPath else { return false }
            return nonEmpty.contains { components.starts(with: $0) }
        }
        func cleaned(_ entries: [PanelNavigationAddress]) -> [PanelNavigationAddress] {
            var result: [PanelNavigationAddress] = []
            for entry in entries where !isRemoved(entry) {
                if result.last != entry { result.append(entry) }
            }
            return result
        }
        backHistory = cleaned(backHistory)
        forwardHistory = cleaned(forwardHistory)
        while backHistory.last == currentNavigationAddress { backHistory.removeLast() }
        while forwardHistory.last == currentNavigationAddress { forwardHistory.removeLast() }
    }

    func enterArchive(at url: URL) {
        guard pendingArchiveNavigation == nil, !isExtractingNestedArchive else {
            loadError = L10n.string("archive.open.busy")
            return
        }
        beginArchiveNavigation(to: .archive(url.standardizedFileURL, []), direction: .new)
    }

    @discardableResult
    func cancelNestedExtraction() -> Bool {
        guard isExtractingNestedArchive else { return false }
        nestedExtractionToken = UUID()
        nestedExtractionCancellation?.cancel()
        nestedExtractionWorker?.cancel()
        nestedExtractionTask?.cancel()
        nestedExtractionFile?.discard(includingPartialDownloads: true)
        nestedExtractionCancellation = nil
        nestedExtractionWorker = nil
        nestedExtractionTask = nil
        nestedExtractionFile = nil
        nestedExtractionProgress = nil
        return true
    }

    /// Extracts an archive member from the currently open archive to a private temporary copy
    /// off the main thread, then opens it as the next level in this panel's archive stack (#224).
    func enterNestedArchive(item: ArchiveItem, temporaryRoot: URL? = nil) {
        guard !isRemoteReadOnly else { loadError = L10n.string("archive.open.remote"); return }
        guard !isLoading, pendingArchiveNavigation == nil, !isExtractingNestedArchive else {
            loadError = L10n.string("archive.open.busy")
            return
        }
        guard item.kind == .file, ArchiveIndex.isBrowsableExtension(URL(fileURLWithPath: item.name)) else { return }
        guard let browser = archiveBrowser, !browser.isLoading, browser.errorMessage == nil,
              let loader = browser.viewerLoader(for: item),
              let cachedIndex = loader.cachedIndex,
              let outerURL = outerArchiveURL ?? archiveStack.first?.browser.archiveURL else { return }
        guard archiveStack.count < maxArchiveDepth else {
            loadError = L10n.string("archive.nested.depthLimit", Int64(maxArchiveDepth))
            return
        }
        guard item.size <= ArchiveIndex.maximumArchiveBytes else {
            loadError = ArchiveBrowserError.archiveTooLarge.localizedDescription
            return
        }
        guard item.size <= ArchiveCopyService.maximumFileBytes else {
            loadError = ArchiveBrowserError.copyLimits.localizedDescription
            return
        }

        let token = UUID()
        nestedExtractionToken = token
        loadError = nil
        let root = temporaryRoot ?? nestedArchiveDirectory
        let tempFile = RemoteViewerFile(root: root)
        let cancellation = ArchiveScanCancellation()
        let extractor = nestedArchiveMemberExtractor
        let parentPrefix = archiveStack.last?.displayPrefixComponents ?? []
        let memberComponents = cachedIndex.components(for: item.path)
        let newDisplayPrefix = parentPrefix + memberComponents
        let parentDirComponents = browser.currentPathComponents
        let parentMemberKey = item.path
        let parentArchiveURL = browser.archiveURL
        let expectedIdentity = loader.expectedIdentity
        let memberPath = loader.memberPath
        let memberName = item.name
        let totalBytes = item.size
        let throttle = NestedExtractionProgressThrottle()

        nestedExtractionFile = tempFile
        nestedExtractionCancellation = cancellation
        nestedExtractionProgress = NestedArchiveExtractionProgress(
            name: memberName,
            extractedBytes: 0,
            totalBytes: totalBytes
        )

        let reportBytes: @Sendable (UInt64) -> Void = { [weak self] bytes in
            guard throttle.admits() || bytes >= totalBytes else { return }
            Task { @MainActor [weak self] in
                guard let self, self.nestedExtractionToken == token else { return }
                self.nestedExtractionProgress?.extractedBytes = bytes
            }
        }

        let worker = Task.detached(priority: .userInitiated) { () throws -> URL in
            do {
                try Task.checkCancellation()
                let preparedURL = try tempFile.prepare(named: memberName)
                let folder = preparedURL.deletingLastPathComponent()
                let result = try extractor(
                    parentArchiveURL,
                    memberPath,
                    expectedIdentity,
                    cachedIndex,
                    folder,
                    cancellation,
                    reportBytes
                )
                switch result {
                case .extracted(let extractedURL):
                    try tempFile.adopt(extractedURL)
                    try Task.checkCancellation()
                    return extractedURL
                case .unsupportedFormat:
                    throw ArchiveBrowserError.invalidArchive
                case .regularOnly:
                    throw ArchiveBrowserError.notRegularFile
                }
            } catch {
                tempFile.discard(includingPartialDownloads: true)
                throw error
            }
        }
        nestedExtractionWorker = worker

        nestedExtractionTask = Task { @MainActor [weak self] in
            do {
                let extractedURL = try await worker.value
                guard let self, self.nestedExtractionToken == token, !Task.isCancelled else {
                    tempFile.discard(includingPartialDownloads: true)
                    return
                }
                self.nestedExtractionTask = nil
                self.nestedExtractionWorker = nil
                self.nestedExtractionCancellation = nil
                self.nestedExtractionFile = nil
                self.nestedExtractionProgress = nil
                let copy = NestedArchiveCopy(file: tempFile, archiveURL: extractedURL)
                let target = PanelNavigationAddress.archive(outerURL, newDisplayPrefix)
                let candidate = ArchiveBrowserModel(archiveURL: extractedURL)
                let frame = ArchiveStackFrame(
                    browser: candidate,
                    displayPrefixComponents: newDisplayPrefix,
                    parentMemberPath: parentMemberKey,
                    parentDirectoryComponents: parentDirComponents,
                    copy: copy
                )
                self.beginNestedArchiveOpen(candidate: candidate, frame: frame, target: target)
            } catch {
                tempFile.discard(includingPartialDownloads: true)
                guard let self, self.nestedExtractionToken == token else { return }
                self.nestedExtractionTask = nil
                self.nestedExtractionWorker = nil
                self.nestedExtractionCancellation = nil
                self.nestedExtractionFile = nil
                self.nestedExtractionProgress = nil
                if error is CancellationError || (error as? ArchiveBrowserError) == .cancelled || Task.isCancelled {
                    return
                }
                self.loadError = error.localizedDescription
            }
        }
    }

    private func beginNestedArchiveOpen(
        candidate: ArchiveBrowserModel,
        frame: ArchiveStackFrame,
        target: PanelNavigationAddress
    ) {
        let fallback = navigationFallback()
        pendingArchiveNavigation = (fallback, target, .new, frame, false)
        archiveBrowser = candidate
        wireArchiveBrowserLoadCompletion(candidate: candidate, isNested: true)
    }

    func revealArchiveMember(at url: URL, memberPath: String) {
        _ = cancelNestedExtraction()
        let components = memberPath.split(separator: "/").dropLast().map(String.init)
        let target = PanelNavigationAddress.archive(url.standardizedFileURL, components)
        if currentNavigationAddress == target, let browser = archiveBrowser {
            closeQuickSearch()
            clearArchiveNavigationSelection()
            archiveSelection = Set(browser.items.filter {
                browser.viewerLoader(for: $0).map { Data($0.memberPath.utf8) == Data(memberPath.utf8) } == true
            }.map(\.path))
            return
        }
        beginArchiveNavigation(to: .archive(url.standardizedFileURL, components), direction: .new,
                               initialMemberPath: memberPath)
    }

    private func beginArchiveNavigation(to target: PanelNavigationAddress, direction: ArchiveNavigationDirection, initialMemberPath: String? = nil) {
        guard !isRemoteReadOnly else { loadError = L10n.string("archive.open.remote"); return }
        guard pendingArchiveNavigation == nil, !isExtractingNestedArchive else {
            loadError = L10n.string("archive.open.busy")
            return
        }
        if isLoading && !isLoadingPlainLocalRefresh {
            loadError = L10n.string("archive.open.busy")
            return
        }
        guard case .archive(let url, _) = target, target != currentNavigationAddress else { return }
        let supersededPlainRefresh = isLoading && isLoadingPlainLocalRefresh
        if supersededPlainRefresh {
            cancelLoading()
        }
        let fallback = navigationFallback()
        let candidate = ArchiveBrowserModel(archiveURL: url, initialMemberPath: initialMemberPath)
        pendingArchiveNavigation = (fallback, target, direction, nil, supersededPlainRefresh)
        archiveBrowser = candidate
        wireArchiveBrowserLoadCompletion(candidate: candidate, isNested: false)
    }

    private func wireArchiveBrowserLoadCompletion(candidate: ArchiveBrowserModel, isNested: Bool) {
        candidate.onLoadCompleted = { [weak self, weak candidate] in
            guard let self, let candidate, self.archiveBrowser === candidate,
                  let pending = self.pendingArchiveNavigation else { return }
            if !isNested, case .archive(_, let components) = pending.target, candidate.errorMessage == nil {
                self.isApplyingPanelArchiveNavigation = true
                candidate.goToBreadcrumb(components)
                self.isApplyingPanelArchiveNavigation = false
                if candidate.currentPathComponents != components {
                    self.failArchiveNavigation(candidate, fallback: pending.fallback, pendingFrame: pending.pendingFrame,
                                               supersededPlainRefresh: pending.supersededPlainRefresh)
                    return
                }
            }
            guard candidate.errorMessage == nil else {
                self.failArchiveNavigation(candidate, fallback: pending.fallback, pendingFrame: pending.pendingFrame,
                                           supersededPlainRefresh: pending.supersededPlainRefresh)
                return
            }
            switch pending.direction {
            case .new: self.recordNavigation(from: pending.fallback.address)
            case .back(let count): self.moveHistory(back: true, count: count, current: pending.fallback.address)
            case .forward(let count): self.moveHistory(back: false, count: count, current: pending.fallback.address)
            }
            if let frame = pending.pendingFrame {
                self.archiveStack.append(frame)
            } else {
                let previousOuter = pending.fallback.archiveStack.first?.browser.archiveURL
                let removedPrefixes = pending.fallback.archiveStack.dropFirst().map(\.displayPrefixComponents)
                self.dismissAndDiscardFrames(pending.fallback.archiveStack, keeping: candidate)
                self.archiveStack = [ArchiveStackFrame(
                    browser: candidate,
                    displayPrefixComponents: [],
                    parentMemberPath: nil,
                    parentDirectoryComponents: nil,
                    copy: nil
                )]
                if let previousOuter, !removedPrefixes.isEmpty {
                    self.pruneNestedHistory(outerURL: previousOuter, removedPrefixes: removedPrefixes)
                }
            }
            self.pendingArchiveNavigation = nil
            self.temporarilyVisibleCreatedHiddenPaths.removeAll()
            self.archiveNavigationAddress = pending.target
            if let outerURL = self.outerArchiveURL {
                self.directory = outerURL.deletingLastPathComponent()
            } else if case .archive(let url, _) = pending.target {
                self.directory = url.deletingLastPathComponent()
            }
            self.pathText = pending.target.path
            self.loadError = nil
            self.permissionTarget = nil
            self.closeQuickSearch()
            self.clearArchiveNavigationSelection()
            if let member = candidate.searchSelectionPath, candidate.items.contains(where: { $0.path == member }) {
                self.archiveSelection = [member]
            }
            self.archiveSortOrder = self.sortOrder
            candidate.onNavigate = { [weak self, weak candidate] components in
                guard let self, let candidate, !self.isApplyingPanelArchiveNavigation,
                      self.archiveBrowser === candidate,
                      let frame = self.archiveStack.last, frame.browser === candidate,
                      let outerURL = self.outerArchiveURL,
                      let previous = self.archiveNavigationAddress else { return }
                let next = PanelNavigationAddress.archive(outerURL, frame.displayPrefixComponents + components)
                guard previous != next else { return }
                self.recordNavigation(from: previous)
                self.archiveNavigationAddress = next
                self.pathText = next.path
                self.loadError = nil
                self.permissionTarget = nil
                self.closeQuickSearch()
                self.clearArchiveNavigationSelection()
                self.onSessionStateChange?()
            }
            self.onSessionStateChange?()
        }
    }

    private func failArchiveNavigation(
        _ candidate: ArchiveBrowserModel,
        fallback: NavigationFallback,
        pendingFrame: ArchiveStackFrame?,
        supersededPlainRefresh: Bool
    ) {
        let message = candidate.errorMessage ?? L10n.string("archive.error.invalid")
        candidate.dismiss()
        pendingFrame?.copy?.requestDiscard()
        pendingArchiveNavigation = nil
        restore(fallback)
        loadError = message
        if supersededPlainRefresh {
            refreshLocalListingSilently()
        }
    }

    private func clearArchiveNavigationSelection() {
        selection.removeAll()
        archiveSelection.removeAll()
        parentRowSelected = false
        quickSearchPreviewID = nil
        locationFocusResetRequest = UUID()
    }

    /// Explicit archive close is an ordinary navigation to its containing folder.
    /// During inner archive extraction or pending open, cancels that step and returns to the outer archive.
    func leaveArchive() {
        if cancelNestedExtraction() { return }
        if let pending = pendingArchiveNavigation {
            archiveBrowser?.dismiss()
            pending.pendingFrame?.copy?.requestDiscard()
            pendingArchiveNavigation = nil
            restore(pending.fallback)
            if pending.supersededPlainRefresh {
                refreshLocalListingSilently()
            }
            return
        }
        guard isBrowsingArchive else { return }
        navigate(to: directory)
    }

    private func detachArchiveForLocalNavigation() {
        archiveStack.removeAll()
        archiveBrowser = nil
        archiveNavigationAddress = nil
        archiveSelection.removeAll()
    }

    private func stackFrameIndex(matching components: [String]) -> Int? {
        for index in archiveStack.indices.reversed() {
            if components.starts(with: archiveStack[index].displayPrefixComponents) {
                return index
            }
        }
        return nil
    }

    func navigateArchiveBreadcrumb(to components: [String]) {
        _ = cancelNestedExtraction()
        guard pendingArchiveNavigation == nil, !archiveStack.isEmpty,
              let outerURL = outerArchiveURL,
              let targetIndex = stackFrameIndex(matching: components) else { return }
        let targetFrame = archiveStack[targetIndex]
        let relative = Array(components.dropFirst(targetFrame.displayPrefixComponents.count))
        if targetIndex == archiveStack.count - 1 {
            targetFrame.browser.goToBreadcrumb(relative)
            return
        }
        // Jumping up out of one or more nested archives: discard popped copies and prune history.
        let poppedFrames = Array(archiveStack[(targetIndex + 1)...])
        let removedPrefixes = poppedFrames.map(\.displayPrefixComponents)
        archiveStack.removeSubrange((targetIndex + 1)...)
        dismissAndDiscardFrames(poppedFrames)
        archiveBrowser = targetFrame.browser
        isApplyingPanelArchiveNavigation = true
        targetFrame.browser.goToBreadcrumb(relative)
        isApplyingPanelArchiveNavigation = false
        let next = PanelNavigationAddress.archive(
            outerURL,
            targetFrame.displayPrefixComponents + targetFrame.browser.currentPathComponents
        )
        archiveNavigationAddress = next
        pathText = next.path
        loadError = nil
        permissionTarget = nil
        forwardHistory.removeAll()
        pruneNestedHistory(outerURL: outerURL, removedPrefixes: removedPrefixes)
        closeQuickSearch()
        clearArchiveNavigationSelection()
        onSessionStateChange?()
    }

    var singleSelectedArchiveItem: ArchiveItem? {
        let selection = visibleArchiveSelection
        guard selection.count == 1 else { return nil }
        return archiveBrowser?.visibleItems.first { selection.contains($0.path) }
    }

    func openArchiveSelection() {
        guard let item = singleSelectedArchiveItem else { return }
        openArchiveDirectory(item)
    }

    func openArchiveDirectory(_ item: ArchiveItem) {
        guard let archiveBrowser, item.isDirectory else { return }
        archiveBrowser.open(item)
        closeQuickSearch()
        archiveSelection.removeAll()
        parentRowSelected = false
    }

    func setArchiveSortOrder(for key: FileSortKey, ascending: Bool? = nil) {
        let nextAscending = ascending ?? (archiveSortOrder.key == key ? !archiveSortOrder.ascending : true)
        archiveSortOrder = FileSortOrder(key: key, ascending: nextAscending)
    }

    var isLiveFilterActive: Bool { isQuickSearchPresented || !quickSearchQuery.isEmpty }

    var archiveRows: [ArchivePanelTableRow] {
        if let archiveBrowser {
            return archiveBrowser.visibleItems.map {
                ArchivePanelTableRow.archive($0, parentComponents: archiveBrowser.currentPathComponents)
            }
        }
        return []
    }

    @ObservationIgnored var visibleArchiveRowsBuilt: (() -> Void)?
    var visibleArchiveRows: [ArchivePanelTableRow] {
        visibleArchiveRowsBuilt?()
        let rows = archiveRows.filter { QuickSearch.matches(query: quickSearchQuery, name: $0.entry.name) }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        return FileEntrySorting.sorted(rows.map(\.entry), by: archiveSortOrder).compactMap { byID[$0.id] }
    }

    var visibleArchiveSelection: Set<String> {
        let selection = archiveSelection
        guard !selection.isEmpty, let archiveBrowser else { return [] }
        let query = quickSearchQuery
        return Set(archiveBrowser.visibleItems.lazy.filter {
            selection.contains($0.path) && QuickSearch.matches(query: query, name: $0.name)
        }.map(\.path))
    }

    var visibleArchiveItemCount: Int {
        guard let items = archiveBrowser?.visibleItems else { return 0 }
        let query = quickSearchQuery
        return query.isEmpty ? items.count : items.count { QuickSearch.matches(query: query, name: $0.name) }
    }

    var visibleSelectedItemCount: Int {
        isBrowsingArchive ? visibleArchiveSelection.count : selectedEntries.count
    }

    var hiddenSelectedItemCount: Int {
        let committed = isBrowsingArchive ? archiveSelection.count : selection.count
        return max(0, committed - visibleSelectedItemCount)
    }

    var selectionSummary: PanelSelectionSummary {
        if let archiveBrowser {
            let selection = archiveSelection
            let parent = archiveBrowser.currentPathComponents
            let entries = selection.isEmpty ? [] : archiveBrowser.visibleItems.compactMap { item -> FileEntry? in
                guard selection.contains(item.path) else { return nil }
                return ArchivePanelTableRow.archive(item, parentComponents: parent).entry
            }
            return PanelSelectionSummary.summarize(entries: entries, selectedIDs: Set(entries.map(\.id)), filter: quickSearchQuery)
        }
        return PanelSelectionSummary.summarize(entries: entries, selectedIDs: selection, filter: quickSearchQuery)
    }

    var selectionUnavailableReason: String? {
        if isLoading || isExtractingNestedArchive || archiveBrowser?.isLoading == true {
            return L10n.string("selection.unavailable.loading")
        }
        if loadError != nil || archiveBrowser?.errorMessage != nil {
            return L10n.string("selection.unavailable.error")
        }
        return nil
    }

    /// Replace committed selection with basename matches in the current visible scope.
    func maskMatchCount(_ mask: String) -> Int {
        guard !mask.isEmpty else { return 0 }
        return quickSearchMatches.filter { QuickSearch.matches(query: mask, name: $0.name) }.count
    }

    @discardableResult
    func replaceSelection(matching mask: String) -> Bool {
        applySelectionMask(mask, mode: .replace)
    }

    /// Reuse the live filter's syntax and normalization instead of adding another glob parser.
    /// Replace clears hidden selections; Add and Remove change only visible matches (#204).
    @discardableResult
    func applySelectionMask(_ mask: String, mode: SelectionMaskMode) -> Bool {
        guard !mask.isEmpty, selectionUnavailableReason == nil else { return false }
        parentRowSelected = false
        let matches: Set<String> = isBrowsingArchive
            ? Set(visibleArchiveRows.filter { QuickSearch.matches(query: mask, name: $0.entry.name) }.map(\.archivePath))
            : Set(visibleEntries.filter { QuickSearch.matches(query: mask, name: $0.name) }.map(\.id))
        func apply(to current: inout Set<String>) {
            switch mode {
            case .replace: current = matches
            case .add: current.formUnion(matches)
            case .remove: current.subtract(matches)
            }
        }
        if isBrowsingArchive { apply(to: &archiveSelection) } else { apply(to: &selection) }
        return true
    }

    /// Toggle only the visible real-item scope; preserve committed hidden IDs.
    @discardableResult
    func invertVisibleSelection() -> Bool {
        guard selectionUnavailableReason == nil else { return false }
        parentRowSelected = false
        if isBrowsingArchive {
            archiveSelection.formSymmetricDifference(Set(visibleArchiveRows.map(\.archivePath)))
        } else {
            selection.formSymmetricDifference(Set(visibleEntries.map(\.id)))
        }
        return true
    }

    var quickSearchMatches: [FileEntry] {
        isBrowsingArchive ? visibleArchiveRows.map(\.entry) : visibleEntries
    }

    var visibleEntries: [FileEntry] {
        guard !quickSearchQuery.isEmpty else { return entries }
        return QuickSearch.matches(query: quickSearchQuery, in: entries)
    }

    func openQuickSearch() {
        openQuickSearch(selectingText: true)
    }

    /// Typing in the list starts the filter with these letters, or adds them to an open one.
    func typeIntoQuickSearch(_ characters: String) {
        if !isQuickSearchPresented { openQuickSearch(selectingText: false) }
        quickSearchQuery.append(contentsOf: characters)
    }

    private func openQuickSearch(selectingText: Bool) {
        isQuickSearchPresented = true
        quickSearchFocusSelectsText = selectingText
        quickSearchFocusRequest += 1
        updateQuickSearchPreview()
    }

    func closeQuickSearch() {
        hideQuickSearchOverlay()
        quickSearchQuery = ""
    }

    func hideQuickSearchOverlay() {
        isQuickSearchPresented = false
        quickSearchPreviewID = nil
    }

    func cancelQuickSearch() {
        if !quickSearchQuery.isEmpty {
            quickSearchQuery = ""
        } else {
            let wasPresented = isQuickSearchPresented
            closeQuickSearch()
            // The closed field may have had the keys; the list takes them back (#253).
            if wasPresented { requestTableFocus() }
        }
    }

    func moveQuickSearchPreview(by offset: Int) {
        let matches = quickSearchMatches
        guard !matches.isEmpty else { quickSearchPreviewID = nil; return }
        let currentIndex = matches.firstIndex { $0.id == quickSearchPreviewID } ?? 0
        let nextIndex = (currentIndex + offset % matches.count + matches.count) % matches.count
        setAnnouncedQuickSearchPreview(matches[nextIndex])
    }

    func focusQuickSearchEntry(_ id: String?) {
        guard isLiveFilterActive, let id, quickSearchMatches.contains(where: { $0.id == id }) else { return }
        quickSearchPreviewID = id
        // VoiceOver reads the row the user moved to; only remember it, so a later change is spoken.
        announcedQuickSearchPreviewID = id
    }

    func confirmQuickSearch() {
        closeQuickSearch()
    }

    private func updateQuickSearchPreview() {
        // Closing the filter after opening a folder needs no preview of the new listing.
        if isBrowsingArchive && !isLiveFilterActive {
            setAnnouncedQuickSearchPreview(nil)
            return
        }
        setAnnouncedQuickSearchPreview(quickSearchMatches.first)
    }

    /// The highlight is only a row tint, so a newly highlighted name is also spoken. An unchanged
    /// highlight, or none, is not announced. The preview also follows loads while no filter
    /// shows it, so what was last spoken is tracked separately.
    private func setAnnouncedQuickSearchPreview(_ entry: FileEntry?) {
        quickSearchPreviewID = entry?.id
        guard isLiveFilterActive, let entry else { announcedQuickSearchPreviewID = nil; return }
        guard entry.id != announcedQuickSearchPreviewID else { return }
        announcedQuickSearchPreviewID = entry.id
        quickSearchAnnouncer(L10n.string("quickSearch.announcement", entry.name))
    }

    /// The current folder's name for VoiceOver: the archive folder, the remote folder or the
    /// server at a remote root, and the volume name at a local root.
    var accessibilityLocationName: String {
        Self.accessibilityLocationName(for: currentNavigationAddress, remoteLabel: isRemoteReadOnly ? remoteLabel : nil)
    }

    static func accessibilityLocationName(for address: PanelNavigationAddress, remoteLabel: String?) -> String {
        switch address {
        case .archive(let url, let components):
            return components.last ?? url.lastPathComponent
        case .directory(let url):
            if !url.isFileURL {
                let name = url.lastPathComponent
                return name.isEmpty || name == "/" ? remoteLabel ?? L10n.string("remote.location") : name
            }
            let root = PanelPathRoot.local(for: url.path)
            if url.standardizedFileURL.path == root.path { return root.title }
            return url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
        }
    }

    private func resetQuickSearchAfterNavigation(from fallback: NavigationFallback?, to target: URL) {
        guard let fallback, fallback.address != .directory(target) else { return }
        closeQuickSearch()
    }

    var canGoParent: Bool {
        if isExtractingNestedArchive { return false }
        if let archiveBrowser { return !archiveBrowser.isLoading }
        if let location = ftpLocation {
            let current = normalizeRemotePath(directory.path)
            let root = normalizeRemotePath(location.path)
            return current != root && remotePathContains(current, root: root)
        }
        guard directory.path != "/" else { return false }
        guard let remoteRoot else { return true }
        return ResolvedPathContainment.resolved(directory) != remoteRoot
    }

    var canGoBack: Bool {
        return !isLoading && pendingArchiveNavigation == nil && !isExtractingNestedArchive && !backHistory.isEmpty
    }

    /// Destinations retained by this tab's existing Back/Forward navigation.
    /// This is a bounded view of that history, not a separate global history store.
    var recentLocalDirectories: [URL] {
        guard !isRemoteReadOnly else { return [] }
        var seen: Set<String> = [directory.standardizedFileURL.path]
        return (Array(backHistory.reversed()) + Array(forwardHistory.reversed()))
            .compactMap { url -> URL? in
                guard let local = url.localDirectoryURL else { return nil }
                let normalized = local.standardizedFileURL
                return seen.insert(normalized.path).inserted ? normalized : nil
            }
            .prefix(10).map { $0 }
    }

    var savedLocalBackHistory: [String] {
        backHistory.compactMap(\.localDirectoryURL).map { $0.standardizedFileURL.path }
    }

    var canGoForward: Bool {
        return !isLoading && pendingArchiveNavigation == nil && !isExtractingNestedArchive && !forwardHistory.isEmpty
    }

    var savedLocalForwardHistory: [String] {
        forwardHistory.compactMap(\.localDirectoryURL).map { $0.standardizedFileURL.path }
    }

    func attachRemoteReadOnly(at root: URL, label: String) {
        closeQuickSearch()
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        smbLocation = nil
        let normalized = ResolvedPathContainment.resolved(root)
        if !isRemoteReadOnly {
            localStateBeforeRemote = LocalState(
                directory: directory,
                pathText: pathText,
                entries: entries,
                selection: selection,
                backHistory: backHistory,
                forwardHistory: forwardHistory
            )
        }
        isRemoteReadOnly = true
        remoteLabel = label
        remoteRoot = normalized
        backHistory.removeAll()
        forwardHistory.removeAll()
        directory = normalized
        pathText = normalized.path
        entries = []
        selection.removeAll()
        parentRowSelected = false
        loadError = nil
        load()
    }

    func attachSMBReadOnly(at root: URL, label: String, location: RemoteLocation) {
        attachRemoteReadOnly(at: root, label: label)
        smbLocation = location
    }

    func prepareMountedDirectory(_ root: URL) {
        loadTask?.cancel()
        loadGeneration += 1
        directory = root.standardizedFileURL
        pathText = directory.path
        entries = []
        selection.removeAll()
        permissionTarget = directory
        isLoadingPlainLocalRefresh = false
        isLoading = false
    }

    func showAccessRequiredError(_ message: String) {
        loadError = message
        isLoadingPlainLocalRefresh = false
        isLoading = false
    }

    var remoteSkippedNotice: String? {
        guard isFTPRemote || isSFTPRemote, !isLoading, loadError == nil, skippedRemoteEntryCount > 0 else { return nil }
        var notices: [String] = []
        if ambiguousRemoteEntryCount > 0 { notices.append(L10n.string("status.ambiguousRemoteItems", ambiguousRemoteEntryCount)) }
        let other = skippedRemoteEntryCount - ambiguousRemoteEntryCount
        if other > 0 { notices.append(L10n.string("status.skippedRemoteItems", other)) }
        return notices.joined(separator: " ")
    }

    /// Shown beside the item count when an open ZIP's names were decoded from a legacy code page.
    var archiveNamesNotice: String? {
        guard let archiveBrowser, !archiveBrowser.isLoading, archiveBrowser.errorMessage == nil,
              archiveBrowser.convertedLegacyNames else { return nil }
        return L10n.string("archive.panel.namesConverted")
    }

    func attachFTPReadOnly(service: FTPConnectionService, location: RemoteLocation, session: RemoteSession, initialEntries: RemoteListing? = nil) {
        guard !isRemoteReadOnly else { return }
        closeQuickSearch()
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        localStateBeforeRemote = LocalState(directory: directory, pathText: pathText, entries: entries,
                                            selection: selection, backHistory: backHistory, forwardHistory: forwardHistory)
        isRemoteReadOnly = true
        remoteLabel = "\(location.scheme.rawValue.uppercased()) · \(location.host):\(location.port)"
        ftpLocation = location; ftpSession = session; ftpService = service
        remoteRoot = ftpURL(location: location, path: location.path)
        backHistory.removeAll(); forwardHistory.removeAll(); selection.removeAll(); parentRowSelected = false
        guard let rootURL = remoteRoot else { return }
        directory = rootURL
        pathText = location.path; loadError = nil; skippedRemoteEntryCount = 0
        if let initialEntries {
            showFTPListing(initialEntries, location: location, directoryPath: location.path)
            isLoadingPlainLocalRefresh = false
            isLoading = false
        } else {
            entries = []; load()
        }
    }

    func attachSFTP(service: SFTPConnectionService, location: RemoteLocation, username: String? = nil) {
        guard !isRemoteReadOnly else { return }
        closeQuickSearch()
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        localStateBeforeRemote = LocalState(directory: directory, pathText: pathText, entries: entries,
                                            selection: selection, backHistory: backHistory, forwardHistory: forwardHistory)
        isRemoteReadOnly = true
        remoteLabel = "SFTP · \(location.host):\(location.port)"
        sftpUsername = username
        sftpLocation = location; sftpService = service; isSFTPConnected = true
        remoteRoot = ftpURL(location: location, path: location.path)
        backHistory.removeAll(); forwardHistory.removeAll(); selection.removeAll(); parentRowSelected = false
        guard let rootURL = remoteRoot else { return }
        directory = rootURL; pathText = location.path; entries = []; loadError = nil; skippedRemoteEntryCount = 0
        loadSFTPListing()
    }

    func detachRemote() {
        guard isRemoteReadOnly else { return }
        closeQuickSearch()
        isRemoteReadOnly = false
        remoteLabel = nil
        remoteRoot = nil
        smbLocation = nil
        ftpLocation = nil; ftpSession = nil; ftpService = nil
        sftpUsername = nil
        sftpLocation = nil; sftpService = nil; isSFTPConnected = false
        skippedRemoteEntryCount = 0
        if let localState = localStateBeforeRemote {
            directory = localState.directory
            pathText = localState.pathText
            entries = localState.entries
            selection = localState.selection
            backHistory = localState.backHistory
            forwardHistory = localState.forwardHistory
        }
        localStateBeforeRemote = nil
        parentRowSelected = false
        loadError = nil
        load()
    }

    func load() {
        guard !isBrowsingArchive else { return }
        if isFTPRemote { loadFTPListing(); return }
        if isSFTPRemote { loadSFTPListing(); return }
        startLoading(directory: directory, fallback: nil)
    }

    static func canonicalDirectoryPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        if let resolved = standardized.path.withCString({ realpath($0, nil) }) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL.path
        }
        return FileDropPlanner.physicalSystemAliasURL(standardized).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func canonicalItemPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let parent = canonicalDirectoryPath(standardized.deletingLastPathComponent())
        return URL(fileURLWithPath: parent)
            .appendingPathComponent(standardized.lastPathComponent)
            .standardizedFileURL
            .path
    }

    func loadAndSelectCreatedFile(at url: URL) {
        let createdURL = url.standardizedFileURL
        let currentDirectory = directory.standardizedFileURL
        let createdParent = createdURL.deletingLastPathComponent().standardizedFileURL
        guard createdURL.isFileURL,
              createdParent == currentDirectory
                || Self.canonicalDirectoryPath(createdParent) == Self.canonicalDirectoryPath(currentDirectory) else { return }
        let panelEntryURL = currentDirectory
            .appendingPathComponent(createdURL.lastPathComponent)
            .standardizedFileURL
        quickSearchQuery = ""
        entryIDToSelectAfterLoad = panelEntryURL.path
        if !showHiddenLocalFiles, panelEntryURL.lastPathComponent.hasPrefix(".") {
            temporarilyVisibleCreatedHiddenPaths.insert(panelEntryURL.path)
        }
        load()
    }

    func setShowHiddenLocalFiles(_ showHidden: Bool) {
        guard showHiddenLocalFiles != showHidden else { return }
        showHiddenLocalFiles = showHidden
        guard !isRemoteReadOnly else { return }
        load()
    }

    func setSortOrder(for key: FileSortKey, ascending: Bool? = nil) {
        let nextAscending = ascending ?? (sortOrder.key == key ? !sortOrder.ascending : true)
        sortOrder = FileSortOrder(key: key, ascending: nextAscending)
        onSessionStateChange?()
        if isFTPRemote || isSFTPRemote {
            // Server rows are already loaded; sort them like a local folder, without a new listing.
            entries = FileEntrySorting.sorted(entries, by: sortOrder)
        } else if !isBrowsingArchive {
            load()
        }
    }

    func cancelLoading() {
        guard isLoading else { return }
        let restoredFallback = pendingFallback != nil
        loadTask?.cancel()
        loadGeneration += 1

        if let fallback = pendingFallback {
            restore(fallback)
            selection = fallback.selection.intersection(Set(entries.map(\.id)))
            backHistory = fallback.backHistory
            forwardHistory = fallback.forwardHistory
        }
        pendingFallback = nil
        entryIDToSelectAfterLoad = nil
        loadError = nil
        isLoadingPlainLocalRefresh = false
        isLoading = false
        if restoredFallback { onSessionStateChange?() }
    }

    func navigate(to url: URL, favoriteFailureMessage: String? = nil) {
        _ = cancelNestedExtraction()
        guard pendingArchiveNavigation == nil else { return }
        if isFTPRemote || isSFTPRemote { navigateFTP(to: url); return }
        let normalized: URL
        do {
            normalized = try validatedRemoteURL(url)
        } catch {
            loadError = error.localizedDescription
            return
        }
        guard .directory(normalized) != currentNavigationAddress else {
            permissionTarget = nil
            load()
            return
        }

        let fallback = navigationFallback()
        recordNavigation(from: currentNavigationAddress)
        beginNavigation(to: normalized, fallback: fallback, favoriteFailureMessage: favoriteFailureMessage)
    }

    var canExchangeLocalNavigation: Bool {
        !isRemoteReadOnly && !isBrowsingArchive && !isLoading
            && loadError == nil && permissionTarget == nil && directory.isFileURL
    }

    /// Exchange loaded navigation state in one MainActor turn. Validate both
    /// folders before touching either panel; never perform a file operation.
    static func exchangeLocalNavigation(_ first: PanelModel, _ second: PanelModel) -> Bool {
        guard first !== second, first.canExchangeLocalNavigation, second.canExchangeLocalNavigation else { return false }
        for panel in [first, second] {
            let values = try? panel.directory.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true,
                  FileManager.default.isReadableFile(atPath: panel.directory.path) else { return false }
        }
        let firstState = first.navigationFallback()
        let secondState = second.navigationFallback()
        first.applyExchangedNavigation(secondState)
        second.applyExchangedNavigation(firstState)
        first.onSessionStateChange?()
        second.onSessionStateChange?()
        return true
    }

    private func applyExchangedNavigation(_ state: NavigationFallback) {
        loadTask?.cancel()
        loadGeneration += 1
        pendingFallback = nil
        isLoadingPlainLocalRefresh = false
        directory = state.directory
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        pathText = state.directory.path
        backHistory = state.backHistory
        forwardHistory = state.forwardHistory
        selection.removeAll()
        archiveSelection.removeAll()
        parentRowSelected = false
        permissionTarget = nil
        entries = FileEntrySorting.sorted(state.entries, by: sortOrder)
        // Keep the pane's filter/overlay, but do not retain the previous location's
        // committed selection or auto-focus an incoming filtered item.
        quickSearchPreviewID = nil
        locationFocusResetRequest = UUID()
    }

    var backHistoryMenu: [PanelNavigationAddress] { Array(backHistory.reversed()) }
    var forwardHistoryMenu: [PanelNavigationAddress] { Array(forwardHistory.reversed()) }

    func goBack() { navigateHistory(back: true, count: 1) }
    func goForward() { navigateHistory(back: false, count: 1) }

    func navigateHistory(back: Bool, count: Int) {
        _ = cancelNestedExtraction()
        let history = back ? backHistory : forwardHistory
        guard !isLoading, pendingArchiveNavigation == nil, count > 0, count <= history.count else { return }
        let target = history[history.count - count]
        if target == currentNavigationAddress {
            moveHistory(back: back, count: count, current: currentNavigationAddress)
            return
        }
        if case .archive(let targetURL, let targetComponents) = target {
            if let outerURL = outerArchiveURL,
               targetURL.standardizedFileURL.path == outerURL.standardizedFileURL.path,
               let targetIndex = stackFrameIndex(matching: targetComponents) {
                let targetFrame = archiveStack[targetIndex]
                let relative = Array(targetComponents.dropFirst(targetFrame.displayPrefixComponents.count))
                isApplyingPanelArchiveNavigation = true
                targetFrame.browser.goToBreadcrumb(relative)
                isApplyingPanelArchiveNavigation = false
                guard targetFrame.browser.errorMessage == nil,
                      targetFrame.browser.currentPathComponents == relative else {
                    loadError = targetFrame.browser.errorMessage ?? L10n.string("archive.error.invalid")
                    return
                }
                let previousAddress = currentNavigationAddress
                moveHistory(back: back, count: count, current: previousAddress)
                if targetIndex < archiveStack.count - 1 {
                    let poppedFrames = Array(archiveStack[(targetIndex + 1)...])
                    let removedPrefixes = poppedFrames.map(\.displayPrefixComponents)
                    archiveStack.removeSubrange((targetIndex + 1)...)
                    dismissAndDiscardFrames(poppedFrames)
                    archiveBrowser = targetFrame.browser
                    archiveNavigationAddress = target
                    pathText = target.path
                    pruneNestedHistory(outerURL: outerURL, removedPrefixes: removedPrefixes)
                } else {
                    archiveNavigationAddress = target
                    pathText = target.path
                }
                loadError = nil
                permissionTarget = nil
                closeQuickSearch()
                clearArchiveNavigationSelection()
                onSessionStateChange?()
                return
            }
            beginArchiveNavigation(to: target, direction: back ? .back(count) : .forward(count))
            return
        }
        let normalized: URL
        do { normalized = try validatedRemoteURL(target.directoryURL) }
        catch { loadError = error.localizedDescription; return }
        let fallback = navigationFallback()
        moveHistory(back: back, count: count, current: currentNavigationAddress)
        if isFTPRemote || isSFTPRemote {
            navigateFTPWithoutPushing(to: normalized, fallback: fallback)
        } else {
            beginNavigation(to: normalized, fallback: fallback)
        }
    }

    // Trim before publishing. Mutating the observed array again in didSet can trap in Release.
    private func recordNavigation(from previous: PanelNavigationAddress) {
        backHistory = Array((backHistory + [previous]).suffix(Self.historyLimit))
        forwardHistory.removeAll()
    }

    private func moveHistory(back: Bool, count: Int, current: PanelNavigationAddress) {
        var source = back ? backHistory : forwardHistory
        var destination = back ? forwardHistory : backHistory
        destination.append(current)
        for _ in 1..<count { destination.append(source.removeLast()) }
        source.removeLast()
        destination = Array(destination.suffix(Self.historyLimit))
        if back { backHistory = source; forwardHistory = destination }
        else { forwardHistory = source; backHistory = destination }
    }

    private func navigationFallback() -> NavigationFallback {
        NavigationFallback(
            directory: directory,
            // An edited path is the requested destination, not the directory
            // currently displayed. Restore the latter if navigation fails.
            pathText: currentNavigationAddress.path,
            entries: entries,
            selection: selection,
            archiveSelection: archiveSelection,
            parentSelected: parentRowSelected,
            address: currentNavigationAddress,
            archiveBrowser: archiveBrowser,
            archiveStack: archiveStack,
            backHistory: backHistory,
            forwardHistory: forwardHistory
        )
    }

    private func beginNavigation(
        to normalized: URL,
        fallback: NavigationFallback,
        favoriteFailureMessage: String? = nil
    ) {
        let validated: URL
        do {
            validated = try validatedRemoteURL(normalized)
        } catch {
            loadError = error.localizedDescription
            return
        }
        detachArchiveForLocalNavigation()
        directory = validated
        pathText = validated.path
        entries = []
        selection.removeAll()
        parentRowSelected = false
        loadError = nil
        startLoading(directory: validated, fallback: fallback, favoriteFailureMessage: favoriteFailureMessage)
    }

    /// Opens a folder given by its path, such as a breadcrumb. A server path keeps its UTF-8
    /// bytes: a file URL would decompose them and could name a sibling folder (#260).
    func navigate(toPath path: String) {
        guard let location = ftpLocation ?? sftpLocation else {
            navigate(to: URL(fileURLWithPath: path))
            return
        }
        guard let target = ftpURL(location: location, path: path) else {
            loadError = FTPConnectionError.invalidLocation.localizedDescription
            return
        }
        navigate(to: target)
    }

    func navigateFromPath(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        if isFTPRemote || isSFTPRemote {
            let unchanged = pathText.utf8.elementsEqual(currentNavigationAddress.path.utf8)
            navigate(toPath: unchanged ? pathText : pathText.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        let targetPath = isBrowsingArchive ? pathText : PathCompletion.expandTilde(in: pathText, homeDirectory: homeDirectory)
        navigate(to: URL(fileURLWithPath: targetPath))
    }

    func setParentRowSelected(_ selected: Bool) {
        parentRowSelected = selected
        if selected {
            selection.removeAll()
            archiveSelection.removeAll()
        }
    }

    /// Backspace, ⌘↑, Go > Enclosing Folder and the ".." row. The folder just left is selected
    /// and revealed when the parent's listing arrives, unless another load or a selection came first.
    func goParent() {
        if cancelNestedExtraction() { return }
        if let archiveBrowser {
            guard pendingArchiveNavigation == nil, !archiveBrowser.isLoading else { return }
            let left = archiveBrowser.currentPath
            if archiveBrowser.canGoParent {
                archiveBrowser.goToParent()
                closeQuickSearch()
                archiveSelection.removeAll()
                parentRowSelected = false
                if archiveBrowser.currentPath != left, archiveBrowser.visibleItems.contains(where: { $0.path == left }) {
                    archiveSelection = [left]
                    revealSelectionRequest = UUID()
                }
                return
            }
            if archiveStack.count > 1, let outerURL = outerArchiveURL {
                let popped = archiveStack.removeLast()
                let parentFrame = archiveStack[archiveStack.count - 1]
                popped.browser.dismiss()
                popped.copy?.requestDiscard()
                self.archiveBrowser = parentFrame.browser
                if let parentDir = popped.parentDirectoryComponents,
                   parentFrame.browser.currentPathComponents != parentDir {
                    isApplyingPanelArchiveNavigation = true
                    parentFrame.browser.goToBreadcrumb(parentDir)
                    isApplyingPanelArchiveNavigation = false
                }
                let parentAddress = PanelNavigationAddress.archive(
                    outerURL,
                    parentFrame.displayPrefixComponents + parentFrame.browser.currentPathComponents
                )
                archiveNavigationAddress = parentAddress
                pathText = parentAddress.path
                loadError = nil
                permissionTarget = nil
                forwardHistory.removeAll()
                pruneNestedHistory(outerURL: outerURL, removedPrefixes: [popped.displayPrefixComponents])
                closeQuickSearch()
                clearArchiveNavigationSelection()
                if let memberKey = popped.parentMemberPath,
                   parentFrame.browser.visibleItems.contains(where: { $0.path == memberKey }) {
                    archiveSelection = [memberKey]
                    revealSelectionRequest = UUID()
                }
                onSessionStateChange?()
                return
            }
            // Leaving the outer archive selects the archive file in its folder.
            let outerName = outerArchiveURL?.lastPathComponent ?? archiveBrowser.archiveURL.lastPathComponent
            selectAfterParentLoad(named: outerName) { navigate(to: directory) }
            closeQuickSearch()
            archiveSelection.removeAll()
            parentRowSelected = false
            return
        }
        guard canGoParent else { return }
        let name = directory.lastPathComponent
        if isFTPRemote || isSFTPRemote {
            selectAfterParentLoad(named: name) { navigateFTP(to: directory.deletingLastPathComponent()) }
            return
        }
        let parent = reader.parent(of: directory)
        selectAfterParentLoad(named: name) { navigate(to: parent) }
    }

    /// A folder or file opened from outside the app (#205): opens `directory` and, for a file,
    /// selects the item named `name` when the listing arrives, replacing the current selection.
    func openFromOutside(_ directory: URL, selecting name: String?) {
        if name != nil {
            selection.removeAll()
            parentRowSelected = false
        }
        selectAfterParentLoad(named: name ?? "") { navigate(to: directory) }
    }

    /// Selects the item named `name` when the listing that is loading now arrives.
    func selectWhenLoaded(named name: String) {
        guard isLoading, !name.isEmpty else { return }
        parentReturnSelection = (loadGeneration, name)
    }

    private func selectAfterParentLoad(named name: String, _ navigation: () -> Void) {
        let generation = loadGeneration
        navigation()
        guard loadGeneration != generation, !name.isEmpty else { return }
        parentReturnSelection = (loadGeneration, name)
    }

    /// Called when a listing of this load generation is shown.
    private func applyParentReturnSelection(loadGeneration generation: Int) {
        guard let pending = parentReturnSelection, pending.loadGeneration == generation else { return }
        parentReturnSelection = nil
        // A hidden folder, one the filter hides or a selection made meanwhile: select nothing.
        guard selection.isEmpty, !parentRowSelected,
              let entry = visibleEntries.first(where: {
                  let name = $0.url.lastPathComponent
                  return isFTPRemote || isSFTPRemote ? name.utf8.elementsEqual(pending.name.utf8) : name == pending.name
              }) else { return }
        selection = [entry.id]
        revealSelectionRequest = UUID()
    }

    var isFTPRemote: Bool { ftpLocation != nil && ftpSession != nil && ftpService != nil }
    var isSFTPRemote: Bool { sftpLocation != nil && sftpService != nil }
    var sftpServiceHandle: SFTPConnectionService? { sftpService }
    var sftpRemoteLocation: RemoteLocation? { sftpLocation }
    var ftpServiceHandle: FTPConnectionService? { ftpService }
    var ftpSessionHandle: RemoteSession? { ftpSession }
    var ftpRemoteLocation: RemoteLocation? { ftpLocation }

    /// Return on an FTP or SFTP link: lists its target as a folder (#190). The path keeps the
    /// link's name; a link that does not lead to a folder leaves the panel where it was.
    func enterRemoteLink(at url: URL, named name: String) {
        guard isFTPRemote || isSFTPRemote else { return }
        navigateFTP(to: url, linkName: name)
    }

    private func navigateFTP(to url: URL, linkName: String? = nil) {
        guard let location = ftpLocation ?? sftpLocation else { return }
        let rootPath = location.path
        let targetPath = RemotePath.withLeadingSlash(url.path)
        guard RemotePath.contains(targetPath, root: rootPath) else {
            loadError = L10n.string("error.remoteRootBoundary"); return
        }
        guard let target = ftpURL(location: location, path: targetPath) else {
            loadError = FTPConnectionError.invalidLocation.localizedDescription
            return
        }
        let fallback = navigationFallback()
        if target != directory { recordNavigation(from: currentNavigationAddress) }
        navigateFTPWithoutPushing(to: target, fallback: fallback, linkName: linkName)
    }

    private func navigateFTPWithoutPushing(to target: URL, fallback: NavigationFallback? = nil, linkName: String? = nil) {
        guard ftpLocation != nil || sftpLocation != nil, let validated = try? validatedRemoteURL(target) else { return }
        temporarilyVisibleCreatedHiddenPaths.removeAll()
        let targetPath = target.path.isEmpty ? "/" : target.path
        directory = validated; pathText = targetPath; entries = []; selection.removeAll(); parentRowSelected = false
        pathText = targetPath
        if isSFTPRemote { loadSFTPListing(fallback: fallback, linkName: linkName) } else { loadFTPListing(fallback: fallback, linkName: linkName) }
    }

    /// The error of a link that was entered with Return and could not be listed as a folder.
    private static func remoteLinkError(_ error: Error, linkName: String?) -> Error {
        guard let linkName else { return error }
        switch error {
        // SFTP: the target is not a folder, or the link is broken.
        case SFTPConnectionError.remoteEntryIsNotARegularFile, SFTPConnectionError.remoteEntryMissing,
             // FTP: the server refused CWD to the link.
             FTPConnectionError.transportFailed(9):
            return RemoteLinkError.notFolder(linkName)
        default:
            return error
        }
    }

    private func loadFTPListing(fallback: NavigationFallback? = nil, linkName: String? = nil) {
        guard let service = ftpService, let session = ftpSession, let location = ftpLocation else { return }
        loadTask?.cancel(); loadGeneration += 1
        let generation = loadGeneration; let targetPath = directory.path.isEmpty ? "/" : directory.path
        pendingFallback = fallback; isLoadingPlainLocalRefresh = false; isLoading = true; loadError = nil
        loadTask = Task { [weak self] in
            do {
                let remoteURL = try RemoteURL(location: location, path: targetPath)
                let listing = try await service.listing(remoteURL, session: session)
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                self.showFTPListing(listing, location: location, directoryPath: targetPath)
                self.pendingFallback = nil; self.isLoadingPlainLocalRefresh = false; self.isLoading = false
                self.resetQuickSearchAfterNavigation(from: fallback, to: self.directory)
                self.applyParentReturnSelection(loadGeneration: generation)
            } catch {
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                self.restore(fallback); self.pendingFallback = nil; self.isLoadingPlainLocalRefresh = false; self.isLoading = false
                self.loadError = location.displayPath(targetPath) + " — "
                    + Self.remoteLinkError(error, linkName: linkName).localizedDescription
            }
        }
    }

    private func loadSFTPListing(fallback: NavigationFallback? = nil, linkName: String? = nil) {
        guard let service = sftpService, let location = sftpLocation else { return }
        // A superseded SFTP listing finishes, and its generation ignores the result: cancelling
        // a request that already runs discards the whole session (#217).
        if loadTask != sftpListingTask { loadTask?.cancel() }
        loadGeneration += 1
        let generation = loadGeneration; let targetPath = directory.path.isEmpty ? "/" : directory.path
        pendingFallback = fallback; isLoadingPlainLocalRefresh = false; isLoading = true; loadError = nil
        loadTask = Task { [weak self] in
            await service.setDisconnectionHandler { [weak self, weak service] in
                guard let self, let service, self.sftpService === service else { return }
                self.isSFTPConnected = false
                self.entries = []
                self.loadError = SFTPConnectionError.notConnected.localizedDescription
            }
            do {
                // The panel's own navigation: a final link to a folder lists that folder (#190).
                let listing = try await service.listing(directory: targetPath, followingLink: true)
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                self.showFTPListing(listing, location: location, directoryPath: targetPath)
                self.pendingFallback = nil; self.isLoadingPlainLocalRefresh = false; self.isLoading = false
                self.resetQuickSearchAfterNavigation(from: fallback, to: self.directory)
                self.applyParentReturnSelection(loadGeneration: generation)
            } catch {
                guard !Task.isCancelled, let self, self.loadGeneration == generation else { return }
                self.restore(fallback); self.pendingFallback = nil; self.isLoadingPlainLocalRefresh = false; self.isLoading = false
                self.loadError = self.isSFTPConnected ? Self.remoteLinkError(error, linkName: linkName).localizedDescription
                    : SFTPConnectionError.notConnected.localizedDescription
            }
        }
        sftpListingTask = loadTask
    }

    /// Shows an FTP or SFTP folder in the panel's sort order. Names that cannot be
    /// used are never shown, so they cannot be selected; they are counted instead.
    func showFTPListing(_ listing: RemoteListing, location: RemoteLocation, directoryPath: String) {
        let ambiguous = RemotePath.ambiguousNames(listing.entries.map(\.name))
        ambiguousRemoteEntryCount = listing.entries.filter { ambiguous.contains($0.name) }.count
        let shown: [FileEntry] = listing.entries.compactMap { entry in
            guard !ambiguous.contains(entry.name) else { return nil }
            guard (try? RemotePath.validateName(entry.name)) != nil else { return nil }
            let childPath = directoryPath == "/" ? "/\(entry.name)" : "\(directoryPath)/\(entry.name)"
            guard let childURL = ftpURL(location: location, path: childPath) else { return nil }
            return FileEntry(remoteURL: childURL, name: entry.name, isDirectory: entry.isDirectory, size: entry.size, modified: entry.modified,
                             isRegularFile: entry.isRegularFile, isSymbolicLink: entry.isSymbolicLink)
        }
        // A refresh may replace the only spelling with its sibling. Never transfer its selection.
        if !selection.isEmpty {
            let retained = Set(selection.map { Data($0.utf8) })
            selection = Set(shown.lazy.map(\.id).filter { retained.contains(Data($0.utf8)) })
        }
        entries = FileEntrySorting.sorted(shown, by: sortOrder)
        skippedRemoteEntryCount = listing.skippedCount + listing.entries.count - shown.count
    }

    func validatedRemoteURL(_ url: URL) throws -> URL {
        if let location = ftpLocation ?? sftpLocation {
            guard url.scheme?.lowercased() == location.scheme.rawValue,
                  url.host == location.host, url.port == location.port,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  remotePathContains(url.path, root: location.path) else {
                throw FTPConnectionError.invalidLocation
            }
            return url
        }
        let normalized = url.standardizedFileURL
        guard let remoteRoot else { return normalized }
        guard ResolvedPathContainment.contains(normalized, within: remoteRoot) else {
            throw SMBConnectionError.pathEscapesMount
        }
        return normalized
    }

    private func ftpURL(location: RemoteLocation, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = location.scheme.rawValue
        components.host = location.host
        components.port = location.port
        components.path = RemotePath.withLeadingSlash(path)
        guard let url = components.url, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    private func normalizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "/" : "/" + trimmed
    }

    private func remotePathContains(_ candidate: String, root: String) -> Bool {
        let candidate = normalizeRemotePath(candidate)
        let root = normalizeRemotePath(root)
        return RemotePath.contains(candidate, root: root)
    }

    func validatedSelectedURLs() throws -> [URL] {
        try selectedEntries.map { try validatedRemoteURL($0.url) }
    }

    private func startLoading(
        directory target: URL,
        fallback: NavigationFallback?,
        favoriteFailureMessage: String? = nil,
        isRestoreChain: Bool = false
    ) {
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        let reader = reader
        let listingTimeout = listingTimeout
        let sortOrder = sortOrder
        let includeExtendedMetadata = showsExtendedFileMetadata || sortOrder.key.needsExtendedMetadata
        let showHidden = showHiddenLocalFiles
        let containmentRoot = remoteRoot
        let visibleHiddenItemPaths = temporarilyVisibleCreatedHiddenPaths
        let restoreFallback = restoreFallback
        self.restoreFallback = nil
        pendingFallback = fallback
        listingTimeoutError = nil
        isLoadingPlainLocalRefresh = fallback == nil && restoreFallback == nil && !isRestoreChain
            && !isRemoteReadOnly && !isFTPRemote && !isSFTPRemote
        isLoading = true

        loadTask = Task { [weak self] in
            do {
                let loadedEntries = try await BoundedFileSystemWork.directories(for: target).run(
                    timeout: listingTimeout,
                    discard: { [weak self] lateEntries in
                        Task { @MainActor [weak self] in
                            await self?.applyLateListing(lateEntries, of: target, generation: generation)
                        }
                    }
                ) {
                    try reader.read(
                        target,
                        showHidden: showHidden,
                        sortOrder: sortOrder,
                        containmentRoot: containmentRoot,
                        visibleHiddenItemPaths: visibleHiddenItemPaths,
                        includeExtendedMetadata: includeExtendedMetadata
                    )
                }

                guard !Task.isCancelled, let self else { return }
                guard self.loadGeneration == generation, self.directory == target else { return }
                if let fallback,
                   fallback.directory.standardizedFileURL != target.standardizedFileURL {
                    self.temporarilyVisibleCreatedHiddenPaths.removeAll()
                }
                self.temporarilyVisibleCreatedHiddenPaths.formIntersection(Set(loadedEntries.map(\.id)))
                self.invalidateFinderTags()
                self.entries = self.inFolderSizeOrder(loadedEntries)
                self.selection = self.selection.intersection(Set(loadedEntries.map(\.id)))
                if let requestedID = self.entryIDToSelectAfterLoad {
                    if loadedEntries.contains(where: { $0.id == requestedID }) {
                        self.selection = [requestedID]
                    } else {
                        let canonicalRequested = Self.canonicalItemPath(URL(fileURLWithPath: requestedID))
                        if let matched = loadedEntries.first(where: {
                            Self.canonicalItemPath($0.url) == canonicalRequested
                        }) {
                            self.selection = [matched.id]
                        }
                    }
                }
                self.entryIDToSelectAfterLoad = nil
                if let fallback {
                    let previousOuter = fallback.archiveStack.first?.browser.archiveURL
                    let removedPrefixes = fallback.archiveStack.dropFirst().map(\.displayPrefixComponents)
                    self.dismissAndDiscardFrames(fallback.archiveStack)
                    if let previousOuter, !removedPrefixes.isEmpty {
                        self.pruneNestedHistory(outerURL: previousOuter, removedPrefixes: removedPrefixes)
                    }
                }
                self.resetQuickSearchAfterNavigation(from: fallback, to: target)
                self.applyParentReturnSelection(loadGeneration: generation)
                self.loadError = nil
                self.permissionTarget = nil
                self.pendingFallback = nil
                self.isLoadingPlainLocalRefresh = false
                self.isLoading = false
                self.onSessionStateChange?()
            } catch {
                guard !Task.isCancelled, let self else { return }
                guard self.loadGeneration == generation, self.directory == target else { return }

                if case let (next, nextFallback)? = restoreFallback?.next(after: error, at: target) {
                    self.directory = next
                    self.pathText = next.path
                    self.restoreFallback = nextFallback
                    self.startLoading(directory: next, fallback: nil, isRestoreChain: true)
                    return
                }

                if fallback == nil, self.pendingFallback == nil {
                    self.entries = []
                    self.pathText = target.path
                }
                self.restore(fallback)
                self.entryIDToSelectAfterLoad = nil
                self.pendingFallback = nil
                let requiresPermission = self.shouldRequestPermission(for: target, after: error)
                self.permissionTarget = requiresPermission ? target : nil
                let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                let isTrash = requiresPermission && target.standardizedFileURL == trash?.standardizedFileURL
                self.loadError = requiresPermission
                    ? L10n.string(isTrash ? "navigation.trashPermission" : "navigation.permissionRequiredForPath", target.path)
                    : (favoriteFailureMessage ?? FileManagerError.navigationMessage(for: error, at: target))
                if case FileSystemWorkError.unavailable = error, self.directory == target {
                    self.listingTimeoutError = self.loadError
                }
                self.isLoadingPlainLocalRefresh = false
                self.isLoading = false
                self.onSessionStateChange?()
            }
        }
    }

    /// macOS can block a listing until the user answers a permission prompt. Use the
    /// late result instead of reading again, so a slow volume cannot cause a reload
    /// loop. Never change the folder: the user may already be working in another one.
    private func applyLateListing(_ lateEntries: [FileEntry], of target: URL, generation: Int) async {
        guard loadGeneration == generation else { return }
        // The result can arrive before the timeout error has been handled.
        await loadTask?.value
        guard loadGeneration == generation, directory == target,
              !isBrowsingArchive, listingTimeoutError != nil else { return }
        entries = inFolderSizeOrder(lateEntries)
        invalidateFinderTags()
        clearListingTimeoutError()
    }

    private func clearListingTimeoutError() {
        guard let error = listingTimeoutError else { return }
        listingTimeoutError = nil
        if loadError == error { loadError = nil }
    }

    private func restore(_ fallback: NavigationFallback?) {
        guard let fallback = fallback ?? pendingFallback else { return }
        directory = fallback.directory
        pathText = fallback.pathText
        archiveStack = fallback.archiveStack
        archiveBrowser = fallback.archiveBrowser
        if case .archive = fallback.address { archiveNavigationAddress = fallback.address }
        else { archiveNavigationAddress = nil }
        entries = fallback.entries
        selection = fallback.selection.intersection(Set(entries.map(\.id)))
        archiveSelection = fallback.archiveSelection
        parentRowSelected = fallback.parentSelected
        // The filter belongs to the panel, so keep edits made while navigation was pending.
        backHistory = fallback.backHistory
        forwardHistory = fallback.forwardHistory
        pendingFallback = nil
    }

    private func shouldRequestPermission(for target: URL, after error: Error) -> Bool {
        return Self.isReadPermissionError(error)
    }

    static func isReadPermissionError(_ error: Error) -> Bool {
        var current = error as NSError
        // Foundation can wrap the POSIX error from a denied directory listing.
        for _ in 0..<8 {
            if current.domain == NSCocoaErrorDomain && current.code == NSFileReadNoPermissionError {
                return true
            }
            if current.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(current.code) {
                return true
            }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = underlying
        }
        return false
    }
}

/// Where a folder restored at launch goes, once, when it cannot be opened. Each step
/// is an ordinary bounded panel load, so nothing is probed on the main thread.
enum RestoredFolderFallback {
    /// Any failure opens Home (legacy per-panel keys).
    case home(URL)
    /// A missing saved tab folder opens its nearest existing ancestor, else Home. Any other
    /// failure keeps the error on the saved folder, so a permission request is never hidden.
    case nearestExistingAncestor(home: URL)
    /// An ancestor being tried: a missing one continues upward, any other failure opens Home.
    case ancestor(home: URL)

    func next(after error: Error, at target: URL) -> (URL, RestoredFolderFallback?)? {
        let home: URL
        switch self {
        case .home(let url): return (url, nil)
        case .nearestExistingAncestor(let url):
            guard Self.isMissingFolder(error) else { return nil }
            home = url
        case .ancestor(let url):
            guard Self.isMissingFolder(error) else { return (url, nil) }
            home = url
        }
        // Walk only up the saved path itself; / and /Volumes are not a useful place to land.
        let parent = target.deletingLastPathComponent().standardizedFileURL
        guard parent.path != target.standardizedFileURL.path,
              parent.path != "/", parent.path != "/Volumes" else { return (home, nil) }
        return (parent, .ancestor(home: home))
    }

    static func isMissingFolder(_ error: Error) -> Bool {
        if case FileManagerError.notDirectory = error { return true }
        guard let code = FileManagerError.posixCode(of: error) else { return false }
        return code == ENOENT || code == ENOTDIR
    }
}

/// #206: Calculate Folder Sizes fills the Size column of this panel's folders.
extension PanelModel {
    /// Queues these folders; at most two scans run at once, one on a volume that may be on the network.
    func calculateFolderSizes(of folders: [FileEntry]) {
        let limit = FolderSizeColumnScanner.concurrencyLimit(isPossiblyNetwork: MountedVolumeTable.isPossiblyNetwork(directory))
        folderSizeScanner.start(folders.map { (id: $0.id, url: $0.url) }, concurrencyLimit: limit)
    }

    /// Stops the calculation and keeps what it found, marked as unfinished. Returns false when
    /// nothing was being calculated.
    @discardableResult
    func cancelFolderSizeCalculation() -> Bool {
        folderSizeScanner.cancel()
    }

    /// Stops the calculation and forgets every size, e.g. when the folder is refreshed.
    func discardFolderSizes() {
        folderSizeScanner.discard()
    }

    /// A refresh the user asked for (Refresh command or the toolbar button): calculated sizes
    /// would be guesses afterwards, so they are dropped and calculated again on request.
    /// Plain `load()` keeps them, e.g. when the sort order changes.
    func refreshListing() {
        discardFolderSizes()
        load()
    }

    /// Sorted by size, folders follow their calculated sizes. The order changes only when a
    /// listing arrives or a calculation run ends, never per batch, so rows do not jump while
    /// sizes appear.
    func inFolderSizeOrder(_ listed: [FileEntry]) -> [FileEntry] {
        guard sortOrder.key == .size, !folderSizes.isEmpty else { return listed }
        return FileEntrySorting.sorted(listed, by: sortOrder, folderSizes: folderSizes.compactMapValues(\.sortBytes))
    }

    fileprivate func publishFolderSizes(_ values: [String: FolderSizeColumnValue], runEnded: Bool) {
        if folderSizes != values { folderSizes = values }
        guard runEnded, sortOrder.key == .size, !isBrowsingArchive else { return }
        let ordered = inFolderSizeOrder(entries)
        if ordered != entries { entries = ordered }
    }
}
