import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class AppModel {
    var leftTabs: [PanelModel]
    var rightTabs: [PanelModel]
    var leftActiveTabID: UUID
    var rightActiveTabID: UUID
    let history = OperationHistory()

    var activePanel: PanelID = .left {
        didSet {
            if activePanel == quickViewPanelID {
                quickViewPanelID = nil
            }
        }
    }
    /// Panel whose content is temporarily replaced by Quick View (#227); never persisted.
    private(set) var quickViewPanelID: PanelID?
    var showBatchRenameSheet = false
    var showSingleRenameSheet = false
    var showSearchSheet = false
    @ObservationIgnored var pendingSearchResult: SearchResult?
    var showNewFolderSheet = false
    var showNewFileSheet = false
    @ObservationIgnored var newFileTarget: NewFileTarget?
    var showSymbolicLinkSheet = false
    @ObservationIgnored var symbolicLinkTarget: SymbolicLinkTarget?
    var showTrashConfirmation = false
    var pendingLocalTrash: PendingLocalTrash?
    var localTrashConfirmationSummary: TrashConfirmationSummary? { pendingLocalTrash?.summary }
    var showSMBConnectionSheet = false
    var showFTPManagerSheet = false
    var showSFTPManagerSheet = false
    var folderComparisonPresentation: FolderComparisonPresentation?
    var fileContentComparisonPresentation: FileContentComparisonPresentation?
    var folderSizePresentation: FolderSizePresentation?
    var itemInformationPresentation: ItemInformationPresentation?
    var checksumPresentation: FileChecksumPresentation?
    var permissionEditorPresentation: PermissionEditorModel?
    var isChangingPermissions = false
    @ObservationIgnored var activePermissionEditor: PermissionEditorModel?
    var viewers: [ContentViewerModel] = []
    /// Where remote viewers keep their private downloads (#198); tests use their own folder.
    @ObservationIgnored var remoteViewerDirectory = RemoteViewerFile.defaultRoot
    /// Where nested archives keep their private extracted copies (#224); tests use their own folder.
    @ObservationIgnored var nestedArchiveDirectory = RemoteViewerFile.nestedArchiveDefaultRoot
    /// Active reader leases keeping nested archive copies alive while F5/extract/test runs (#224).
    @ObservationIgnored var activeNestedArchiveLeases: [UUID: [NestedArchiveLease]] = [:]
    @ObservationIgnored var activeNestedArchiveCopies: [UUID: [NestedArchiveCopy]] = [:]
    /// F4 on a server file (#219): one entry per edited copy, shown in the main window.
    var remoteEdits: [RemoteEditSession] = []
    /// Where remote edits keep their private copies; tests use their own folder.
    @ObservationIgnored var remoteEditDirectory = RemoteEditSession.defaultRoot
    /// Opens a file with an application; tests record it and never start an editor.
    @ObservationIgnored var editorOpener: @MainActor (_ file: URL, _ application: URL,
                                                      _ failed: @escaping @MainActor (String) -> Void) -> Void = { file, application, failed in
        NSWorkspace.shared.open([file], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let message = error?.localizedDescription else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { failed(message) } }
        }
    }
    /// Shows a file in Finder; tests record it instead.
    @ObservationIgnored var fileRevealer: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    /// Opens the user's Trash in Finder (#228); tests inject a recorder and never touch the real Trash.
    @ObservationIgnored var trashOpener: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Resolves the user's Trash location without listing or reading it (#228); tests override for error paths.
    @ObservationIgnored var trashLocationProvider: () throws -> URL = {
        try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    }
    var smbIsConnecting = false
    var smbStatusMessage: String?
    var recentSMBServers: [String]
    var isEditingFinderTags = false
    var errorMessage: String?
    var renameSources: [URL] = []
    var singleRenameSource: URL?
    var mutationState: MutationState?
    var showPermanentDeleteConfirmation = false
    var isPreparingPermanentDelete = false
    var pendingPermanentDelete: PendingPermanentDelete?
    private(set) var isPermanentDeleteRunning = false
    @ObservationIgnored var permanentDeleteTask: Task<Void, Never>? {
        didSet { isPermanentDeleteRunning = permanentDeleteTask != nil }
    }
    var permanentDeleteProgress: PermanentDeleteProgress?
    @ObservationIgnored var permanentDeletePreparationTask: Task<Void, Never>?
    @ObservationIgnored var permanentDeletePreparationWorkerTask: Task<PermanentDeletionSnapshot, Error>?
    @ObservationIgnored var permanentDeleteToken: UUID?
    var completedTransfers: [CompletedTransfer] = []
    @ObservationIgnored var transferExpiryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var progressRateSmoother = TransferRateSmoother()
    @ObservationIgnored var lastProgressPublishUptime: TimeInterval = 0
    @ObservationIgnored var lastProgressSampleUptime: TimeInterval = 0
    @ObservationIgnored var retryingTransferIDs = Set<UUID>()
    @ObservationIgnored private var volumeUnmountCancellable: AnyCancellable?
    var queuedFileOperations: [QueuedFileOperation] = []
    var mirrorRecoveryJournal: FolderMirrorJournal?
    var isRollingBackMirrorRecovery = false
    var isCheckingMirrorRecovery = false
    /// Replaced originals of an unfinished batch that the user sees now, and those that wait until no
    /// other sheet is open.
    var replacedOriginalsPresentation: ReplacedOriginalsPresentation?
    var waitingReplacedOriginals: ReplacedOriginalsPresentation?
    @ObservationIgnored let replacedOriginalsDirectory: URL?
    var isFileOperationQueuePaused = false
    var isFTPDownloadBusy = false
    var isFTPMutationBusy = false
    var showHiddenLocalFiles = false
    /// The user chose to cancel file operations and quit, so no change or question may start.
    var isQuitting = false
    /// Failures since the quit dialog opened. Nil means that nobody is quitting.
    @ObservationIgnored var quitFailures: [String]?

    var hasBlockingModalPresentation: Bool {
        isQuitting || showBatchRenameSheet || showSingleRenameSheet || showSearchSheet || showNewFolderSheet || showNewFileSheet || showSymbolicLinkSheet || showTrashConfirmation || showPermanentDeleteConfirmation ||
        showSMBConnectionSheet || showFTPManagerSheet || showSFTPManagerSheet || errorMessage != nil ||
        fileContentComparisonPresentation != nil || folderSizePresentation != nil || itemInformationPresentation != nil || checksumPresentation != nil || permissionEditorPresentation != nil
    }

    /// Item shown by Quick View, derived solely from the active panel's loaded state (#227).
    var quickViewItem: QuickViewItem {
        let panel = active
        if panel.isBrowsingArchive || panel.isRemoteReadOnly || panel.isFTPRemote || panel.isSFTPRemote
            || !panel.directory.isFileURL {
            return .unsupportedLocation
        }
        guard !panel.parentRowSelected else { return .empty }
        let selected = panel.selectedEntries
        guard selected.count == 1, let entry = selected.first else { return .empty }
        guard entry.url.isFileURL else { return .unsupportedLocation }
        let url = entry.url.standardizedFileURL
        if entry.isDirectory { return .folder(url) }
        // An empty file shows the same message as F3 instead of a blank Quick Look area (#245).
        if !entry.isSymbolicLink, entry.selectionSize == .knownRegularFile(0) { return .emptyFile(url) }
        return .file(url)
    }

    func toggleQuickView() {
        quickViewPanelID = quickViewPanelID == nil ? (activePanel == .left ? .right : .left) : nil
    }

    /// Ends Quick View before a command that targets or displays the other panel (#227).
    func endQuickViewForOtherPanelTarget() {
        quickViewPanelID = nil
    }

    /// A panel hidden behind Quick View does not accept drops or clipboard writes (#232).
    func acceptsFileDrop(on panelID: PanelID) -> Bool {
        quickViewPanelID != panelID
    }

    let operations: SafeFileOperations
    let fileOperationRunner: any FileOperationRunning
    let permanentDeletionSnapshotPreparer: PermanentDeletionSnapshotPreparer
    let copyConflictResolver: CopyConflictResolver
    let fileClipboardPasteboard: NSPasteboard
    let renameService: BatchRenameService
    let permissionStore: FolderPermissionStore
    let folderComparisonService: FolderComparisonService
    let favoriteFolders: FavoriteFolders
    let previewService: PreviewService
    let sessionDefaults: UserDefaults
    /// Shows the Share menu for local files; tests record the URLs instead (#205).
    @ObservationIgnored var sharePresenter: @MainActor ([URL], PanelID) -> Void = { SharePicker.present($0, panelID: $1) }
    /// Folders opened from outside the app that wait for a sheet to close (#205).
    @ObservationIgnored var pendingExternalOpens: [ExternalOpenRequest] = []
    @ObservationIgnored var externalOpenTask: Task<Void, Never>?
    /// An app-modal window, such as an Open panel, also holds such a request; tests replace it.
    @ObservationIgnored var isAppModalWindowOpen: @MainActor () -> Bool = { NSApp?.modalWindow != nil }
    /// Opens a local file in its default application; tests inject a recorder.
    @ObservationIgnored var openWithDefaultApplication: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Lists the folder that Duplicate proposes a name in, only when it is invoked. Tests count its reads.
    @ObservationIgnored var duplicateFileManager: FileManager = .default
    @ObservationIgnored var transferConfirmationPresenter: (TransferConfirmation) -> String? = { $0.present() }
    @ObservationIgnored var transferDestinationValidator: @Sendable (URL) -> Bool = { url in
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }
    @ObservationIgnored var transferDestinationTimeout: TimeInterval = 1
    @ObservationIgnored var transferConfirmationTask: Task<Void, Never>?
    @ObservationIgnored var permanentDeletionRunner: @Sendable (
        [ConfirmedDeletionTarget], URL, FileObjectIdentity, (Int) -> Void
    ) throws -> Void = { try PermanentFileDeletion.remove($0, from: $1, expectedRootIdentity: $2, progress: $3) }
    @ObservationIgnored var mirrorRecoveryRollbackRunner: @Sendable (FolderMirrorJournal) throws -> Void = {
        try FolderCopyReceipt.rollbackMirror($0)
    }
    let folderComparisonPermissionRequester: FolderComparisonPermissionRequester
    let folderAccessRequester: (URL, String?, Bool) async -> FolderAccessResult
    let searchService = SearchService()
    let smbService: SMBConnectionService
    let ftpManager: FTPConnectionManagerModel
    let sftpManager: SFTPConnectionManagerModel
    let archiveService: any ArchiveService
    @ObservationIgnored var pendingSMBSession: SMBRemoteSession?
    @ObservationIgnored var smbConnectTask: Task<Void, Never>?
    @ObservationIgnored var fileOperationTask: Task<Void, Never>?
    @ObservationIgnored var localTransferControl: LocalTransferControl?
    @ObservationIgnored var ftpDownloadTask: Task<Void, Never>?
    @ObservationIgnored var ftpMutationTask: Task<Void, Never>?
    @ObservationIgnored var canCancelFTPMutation = false
    @ObservationIgnored var finderTagsTask: Task<Void, Never>?
    @ObservationIgnored var mirrorRecoveryTask: Task<Void, Never>?
    @ObservationIgnored var ftpDownloadGeneration = 0
    @ObservationIgnored var archiveTask: Task<Void, Never>?
    @ObservationIgnored var smbConnectionGeneration = 0
    @ObservationIgnored var smbTargetTabID: UUID?
    @ObservationIgnored var smbTargetPanelID: PanelID?
    var ftpDownloadSourceTabID: UUID?
    private(set) var isFolderComparisonRunning = false
    @ObservationIgnored var folderComparisonTask: Task<Void, Never>? {
        didSet { isFolderComparisonRunning = folderComparisonTask != nil }
    }
    private(set) var isFileContentComparisonTaskRunning = false
    @ObservationIgnored var fileContentComparisonTask: Task<Void, Never>? {
        didSet { isFileContentComparisonTaskRunning = fileContentComparisonTask != nil }
    }
    @ObservationIgnored var folderSizeTask: Task<FolderSizeOutcome, Never>?
    @ObservationIgnored var itemInformationTask: Task<ItemInformation?, Never>?
    @ObservationIgnored var fileContentComparisonWorkerTask: Task<FileContentComparisonResult, Error>?
    let fileContentComparisonService = FileContentComparisonService()
    private(set) var isFileByteComparisonTaskRunning = false
    @ObservationIgnored var fileByteComparisonTask: Task<Void, Never>? {
        didSet { isFileByteComparisonTaskRunning = fileByteComparisonTask != nil }
    }
    @ObservationIgnored var fileByteComparisonWorkerTask: Task<FileByteComparisonResult, Error>?
    @ObservationIgnored var folderCopyTask: Task<Void, Never>?
    let folderCopyService = FolderCopyService()
    @ObservationIgnored var folderCopyRequestPresentationIDs: [UUID: UUID] = [:]
    var activeQueuedFileOperation: QueuedFileOperation?
    @ObservationIgnored var activeMutationFootprint: FileMutationFootprint?
    @ObservationIgnored var ftpLocalFootprint: FileMutationFootprint?
    @ObservationIgnored var permanentDeleteFootprint: FileMutationFootprint?
    /// A local rename runs off the main actor and keeps its paths reserved until it has ended.
    private(set) var isRenameRunning = false
    @ObservationIgnored var renameTask: Task<Void, Never>? {
        didSet { isRenameRunning = renameTask != nil }
    }
    @ObservationIgnored var renameWorker: Task<RenameReceipt, Error>?
    @ObservationIgnored var renameFootprint: FileMutationFootprint?
    /// Volumes (by `LocalVolume.id`) whose eject has been requested and has not ended yet.
    var ejectingVolumeIDs: Set<String> = []
    /// The Places and disks snapshot shared by the bars and the Go menu.
    @ObservationIgnored var volumeStore = LocalVolumeStore()
    @ObservationIgnored var volumeMenuNavigationTask: Task<Void, Never>?
    let volumeUnmounter: VolumeUnmounter

    convenience init(userDefaults: UserDefaults = .standard, sftpSecrets: (any SFTPProfileSecretStore)? = nil,
                     ftpCredentials: (any FTPProfileCredentialStore)? = nil,
                     volumeUnmounter: @escaping VolumeUnmounter = AppModel.systemVolumeUnmounter) {
        self.init(
            previewService: QuickLookPreviewService(),
            smbService: SMBConnectionService(),
            archiveService: SystemArchiveService(),
            userDefaults: userDefaults,
            sftpSecrets: sftpSecrets,
            ftpCredentials: ftpCredentials,
            volumeUnmounter: volumeUnmounter
        )
    }

    init(
        previewService: PreviewService,
        smbService: SMBConnectionService = SMBConnectionService(),
        archiveService: any ArchiveService = SystemArchiveService(),
        userDefaults: UserDefaults = .standard,
        sftpSecrets: (any SFTPProfileSecretStore)? = nil,
        ftpCredentials: (any FTPProfileCredentialStore)? = nil,
        fileOperationRunner: (any FileOperationRunning)? = nil,
        fileClipboardPasteboard: NSPasteboard = .general,
        copyConflictResolver: CopyConflictResolver? = nil,
        folderComparisonService: FolderComparisonService = FolderComparisonService(),
        folderComparisonPermissionRequester: FolderComparisonPermissionRequester? = nil,
        folderAccessRequester: ((URL, String?, Bool) async -> FolderAccessResult)? = nil,
        permanentDeletionSnapshotPreparer: @escaping PermanentDeletionSnapshotPreparer = { root, sources, remoteRoot in
            try PermanentFileDeletion.captureSnapshot(root: root, sources: sources, remoteRoot: remoteRoot)
        },
        fileOperationCalls: FileOperationCalls = FileOperationCalls(),
        volumeUnmounter: @escaping VolumeUnmounter = AppModel.systemVolumeUnmounter
    ) {
        self.volumeUnmounter = volumeUnmounter
        let permissionStore = FolderPermissionStore(defaults: userDefaults)
        let home = FolderPermissionStore.userHomeDirectory
        let showHiddenLocalFiles = Self.restoredShowHiddenLocalFiles(from: userDefaults)
        let restoredTabs = Self.restoredTabs(defaults: userDefaults, home: home, showHiddenLocalFiles: showHiddenLocalFiles)
        self.permissionStore = permissionStore
        self.folderComparisonService = folderComparisonService
        self.folderComparisonPermissionRequester = folderComparisonPermissionRequester ?? { url, purpose in
            permissionStore.requestAccess(for: url, purpose: purpose)
        }
        self.folderAccessRequester = folderAccessRequester ?? { url, purpose, requiresExactSelection in
            await permissionStore.requestAccessWithoutBlocking(
                for: url,
                purpose: purpose,
                requiringExactSelection: requiresExactSelection
            )
        }
        favoriteFolders = FavoriteFolders(defaults: userDefaults)
        self.previewService = previewService
        self.sessionDefaults = userDefaults
        self.recentSMBServers = userDefaults.stringArray(forKey: "recentSMBServers") ?? []
        self.showHiddenLocalFiles = showHiddenLocalFiles
        self.smbService = smbService
        self.ftpManager = FTPConnectionManagerModel(
            profileStore: FTPProfileStore(defaults: userDefaults),
            preferencesStore: FTPManagerPreferencesStore(defaults: userDefaults),
            credentialStore: ftpCredentials
        )
        self.sftpManager = SFTPConnectionManagerModel(profilesStore: SFTPProfileStore(defaults: userDefaults), secrets: sftpSecrets)
        self.archiveService = archiveService
        self.copyConflictResolver = copyConflictResolver ?? { source, destination in
            await Self.resolveCopyConflict(source: source, destination: destination)
        }
        self.permanentDeletionSnapshotPreparer = permanentDeletionSnapshotPreparer
        leftTabs = restoredTabs.left
        rightTabs = restoredTabs.right
        leftActiveTabID = restoredTabs.leftActiveID
        rightActiveTabID = restoredTabs.rightActiveID
        activePanel = Self.restoredActivePanel(defaults: userDefaults)
        operations = SafeFileOperations(history: history, calls: fileOperationCalls)
        replacedOriginalsDirectory = fileOperationCalls.mirrorJournalDirectory
        self.fileOperationRunner = fileOperationRunner ?? operations
        self.fileClipboardPasteboard = fileClipboardPasteboard
        renameService = BatchRenameService(history: history, renameExclusively: fileOperationCalls.renameExclusively)
        for panel in leftTabs + rightTabs { observeTabSession(panel) }
        persistPanelSession()
        volumeUnmountCancellable = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .sink { [weak self] notification in
                guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                Task { @MainActor [weak self] in self?.handleVolumeUnmount(url) }
            }
        refreshMirrorRecovery()
        findReplacedOriginals()
    }
    deinit {
        smbConnectTask?.cancel()
        fileOperationTask?.cancel()
        archiveTask?.cancel()
        permanentDeletePreparationTask?.cancel()
        permanentDeletePreparationWorkerTask?.cancel()
        permanentDeleteTask?.cancel()
        ftpDownloadTask?.cancel()
        ftpMutationTask?.cancel()
        folderComparisonTask?.cancel()
        fileContentComparisonTask?.cancel()
        folderSizeTask?.cancel()
        fileContentComparisonWorkerTask?.cancel()
        fileByteComparisonTask?.cancel()
        fileByteComparisonWorkerTask?.cancel()
        folderCopyTask?.cancel()
        renameWorker?.cancel()
        externalOpenTask?.cancel()
        for task in transferExpiryTasks.values { task.cancel() }
    }
}
