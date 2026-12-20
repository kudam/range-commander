import AppKit
import Darwin
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The local copy as the app last verified it: just downloaded or just uploaded (#219).
/// An editor may save in place or write a new file and rename it over the copy, so the
/// identity, size and modification time together say whether the copy is still that file.
struct RemoteEditCopyState: Equatable, Sendable {
    let identity: FileObjectIdentity
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    /// The regular file at `url` itself, never followed through a link; nil for anything else.
    static func capture(at url: URL) -> Self? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Self(identity: FileObjectIdentity(info), size: Int64(info.st_size),
                    modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }
}

/// Notices saves of the edited copy (#219): writes to the file itself and, because many editors
/// save by writing a new file and renaming it over the old one, changes of the folder. The file
/// is watched again after each such change. Several events in a row cause one check.
@MainActor
final class RemoteEditWatcher {
    /// How long events are collected before one check; tests may shorten it.
    static var delay: TimeInterval = 0.25

    private let file: URL
    private let onChange: @MainActor () -> Void
    private var folderSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    init(file: URL, onChange: @escaping @MainActor () -> Void) {
        self.file = file
        self.onChange = onChange
        folderSource = Self.source(file.deletingLastPathComponent().path, flags: O_DIRECTORY,
                                   mask: [.write, .delete, .rename, .revoke]) { [weak self] _ in
            self?.watchFile()
            self?.schedule()
        }
        watchFile()
    }

    isolated deinit { stop() }

    func stop() {
        pending?.cancel()
        pending = nil
        folderSource?.cancel()
        folderSource = nil
        fileSource?.cancel()
        fileSource = nil
    }

    private func watchFile() {
        guard folderSource != nil else { return }
        fileSource?.cancel()
        fileSource = Self.source(file.path, flags: O_NOFOLLOW, mask: [.write, .extend, .attrib, .delete, .rename, .link, .revoke]) { [weak self] events in
            if !events.isDisjoint(with: [.delete, .rename, .revoke]) { self?.watchFile() }
            self?.schedule()
        }
    }

    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.onChange() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
    }

    private static func source(_ path: String, flags: Int32, mask: DispatchSource.FileSystemEvent,
                               handler: @escaping @MainActor (DispatchSource.FileSystemEvent) -> Void) -> DispatchSourceFileSystemObject? {
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC | flags)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: .main)
        source.setEventHandler { [weak source] in
            guard let events = source?.data else { return }
            MainActor.assumeIsolated { handler(events) }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        return source
    }
}

enum RemoteEditError: LocalizedError, Equatable {
    case link(String), notFile(String), missing(String), notReplaceable(String, String)
    case unicodeRename(String, String)
    /// The server file, and the staged upload left on the server when the change was found
    /// right before the rename (#236).
    case changedDuringUpload(String, keptUpload: String?), copyMissing(String)

    var errorDescription: String? {
        switch self {
        case .link(let name): L10n.string("edit.remote.link", name)
        case .notFile(let name): L10n.string("edit.remote.notFile", name)
        case .missing(let name): L10n.string("edit.remote.missing", name)
        case .notReplaceable(let server, let copy): L10n.string("edit.remote.notReplaceable", server, copy)
        case .unicodeRename(let server, let copy): L10n.string("edit.remote.unicodeRename", server, copy)
        case .changedDuringUpload(let server, nil): L10n.string("edit.remote.changedDuringUpload", server)
        case .changedDuringUpload(let server, let kept?): L10n.string("edit.remote.changedBeforeReplace", server, kept)
        case .copyMissing(let path): L10n.string("edit.remote.copyMissing", path)
        }
    }
}

/// One file on an FTP/FTPS/SFTP server edited through a private local copy (#219). The copy is
/// uploaded only after the user confirms, and a copy with changes that were not uploaded is
/// never removed without the user's decision.
@MainActor
@Observable
final class RemoteEditSession: Identifiable {
    enum Phase: Equatable {
        case downloading(received: Int64, total: Int64?)
        /// The copy is as the app last verified it.
        case editing
        /// Saved in the editor and not uploaded: the main window asks whether to upload.
        case changed
        /// Looking at the server file before the upload.
        case checking
        case uploading(sent: Int64, total: Int64)
        /// The upload failed or was cancelled; the copy stays.
        case failed(String)
    }

    /// How the server file differs from the state downloaded or last uploaded.
    enum ServerChange: Equatable { case changed, missing, unknown }

    static var defaultRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-RemoteEdit", isDirectory: true)
    }

    let id = UUID()
    let name: String
    let remotePath: String
    let location: RemoteLocation

    enum Account: Equatable {
        case username(Data)
        case ftp(UUID)
        case sftp(ObjectIdentifier)

        @MainActor init?(panel: PanelModel) {
            if let service = panel.sftpServiceHandle {
                self = panel.sftpUsername.map { .username(Data($0.utf8)) } ?? .sftp(ObjectIdentifier(service))
            } else if let session = panel.ftpSessionHandle {
                self = session.username.map { .username(Data($0.utf8)) } ?? .ftp(session.id)
            } else {
                return nil
            }
        }
    }

    enum Connection: Equatable {
        case ftp(UUID)
        case sftp(ObjectIdentifier)

        @MainActor init?(panel: PanelModel) {
            if let service = panel.sftpServiceHandle {
                // The edit retains the service through SFTPTransferService, so its ID cannot be reused.
                self = .sftp(ObjectIdentifier(service))
            } else if let session = panel.ftpSessionHandle {
                self = .ftp(session.id)
            } else {
                return nil
            }
        }
    }

    let connection: Connection?
    let account: Account?
    /// The "(connection N)" label among edits of this account and exact path, assigned once when
    /// the edit starts (#272) so that stored notes and errors keep naming the same connection.
    @ObservationIgnored fileprivate(set) var connectionNumber = 1
    @ObservationIgnored weak var model: AppModel?

    func matches(_ location: RemoteLocation, path: String) -> Bool {
        self.location.scheme == location.scheme && self.location.host == location.host
            && self.location.port == location.port && remotePath.utf8.elementsEqual(path.utf8)
    }

    private var needsAccountLabel: Bool {
        model?.remoteEdits.contains { $0 !== self && $0.matches(location, path: remotePath) } == true
    }

    private var needsServiceLabel: Bool {
        model?.remoteEdits.contains {
            $0.location.host == location.host
                && ($0.location.scheme != location.scheme || $0.location.port != location.port)
                && $0.remotePath.utf8.elementsEqual(remotePath.utf8)
        } == true
    }

    private var needsQualifiedLabel: Bool { needsAccountLabel || needsServiceLabel }

    var serverPath: String { serverForm(of: remotePath) }

    var rowMessage: String {
        switch phase {
        case .downloading: L10n.string("edit.remote.downloading", needsQualifiedLabel ? serverPath : name)
        case .editing: L10n.string("edit.remote.editing", name, serverPath)
        case .changed: L10n.string("edit.remote.question", name, serverPath)
        case .checking: L10n.string("edit.remote.checking", serverPath)
        case .uploading: L10n.string("edit.remote.uploading", name, serverPath)
        case .failed(let reason): needsQualifiedLabel && !reason.contains(serverPath) ? serverPath + " — " + reason : reason
        }
    }

    var phase: Phase
    /// A remark on the last upload, such as a modification time the server did not keep.
    var note: String?
    private(set) var localURL: URL?
    @ObservationIgnored let service: any RemoteTransferService
    @ObservationIgnored let file: RemoteViewerFile
    /// The server file as downloaded or last uploaded; nil when the server could not say.
    @ObservationIgnored private(set) var baseline: RemoteEntry?
    /// The lookup after the last upload found a file that is not the uploaded copy (#251): another
    /// client may have written it, so the next upload asks whatever the server reports.
    @ObservationIgnored private var baselineUnverified = false
    @ObservationIgnored private(set) var verified: RemoteEditCopyState?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var watcher: RemoteEditWatcher?

    init(name: String, remotePath: String, location: RemoteLocation, service: any RemoteTransferService,
         file: RemoteViewerFile, total: Int64?, account: Account? = nil, connection: Connection? = nil) {
        self.connection = connection
        self.account = account
        self.name = name
        self.remotePath = remotePath
        self.location = location
        self.service = service
        self.file = file
        phase = .downloading(received: 0, total: total)
    }

    /// Another path on this server, in the same form as `serverPath`.
    func serverForm(of path: String) -> String {
        let host = location.host.contains(":") && !location.host.hasPrefix("[") ? "[\(location.host)]" : location.host
        let service = needsServiceLabel
        let prefix = service ? "\(location.scheme.rawValue)://" : ""
        let target = service ? "\(host):\(location.port)\(path)" : host + ":" + path
        guard needsAccountLabel else { return prefix + target }
        guard case .username(let bytes) = account else { return prefix + "#" + id.uuidString + "@" + target }
        let qualified = prefix + String(decoding: bytes, as: UTF8.self) + "@" + target
        // F4 keeps one edit per connection for this account and exact path.
        guard let peers = model?.remoteEdits.filter({ $0.isPeer(of: self) }), peers.count > 1 else { return qualified }
        return L10n.string("edit.remote.connection", qualified, connectionNumber)
    }

    fileprivate func isPeer(of other: RemoteEditSession) -> Bool {
        account == other.account && matches(other.location, path: other.remotePath)
    }

    /// SFTP reports and sets permission bits; FTP has none in its protocol.
    var keepsPermissions: Bool { location.scheme == .sftp }

    var isTransferring: Bool {
        switch phase {
        case .checking, .uploading: true
        default: false
        }
    }

    var canUpload: Bool {
        switch phase {
        case .changed, .failed: localURL != nil
        default: false
        }
    }

    /// Edits that exist only in the copy: saved and not uploaded, being uploaded, or failed.
    /// Read from the disk, so a save the watcher has not reported yet counts too.
    var hasUnuploadedChanges: Bool {
        guard let localURL else { return false }
        switch phase {
        case .downloading: return false
        case .checking, .uploading: return true
        case .changed, .failed: return RemoteEditCopyState.capture(at: localURL) != nil
        case .editing:
            guard let current = RemoteEditCopyState.capture(at: localURL) else { return false }
            return current != verified
        }
    }

    func reportDownloaded(_ bytes: Int64) {
        guard case .downloading(let received, let total) = phase, bytes > received else { return }
        phase = .downloading(received: bytes, total: total)
    }

    func reportUploaded(_ bytes: Int64) {
        guard case .uploading(let sent, let total) = phase, bytes > sent else { return }
        phase = .uploading(sent: bytes, total: total)
    }

    func didDownload(to url: URL, server: RemoteEntry, copy: RemoteEditCopyState) {
        localURL = url
        baseline = server
        baselineUnverified = false
        verified = copy
        phase = .editing
    }

    /// The copy as it was uploaded becomes the verified state, and the server file as it is now
    /// becomes the state that the next upload compares with, but only while it matches the uploaded
    /// copy (#251): a regular file of the copy's size, as far as the server reports it, and, when the
    /// server confirmed the copy's time (SFTP fsetstat, FTP MFMT with 213), of its modification time
    /// within two seconds (#258). A server without MFMT or one that refused it keeps its own time,
    /// which is not compared. Otherwise another client may have written the file after the rename,
    /// and the next upload asks. A write between RNTO and MFMT gets the copy's time and is not
    /// detected when its size is the same.
    func didUpload(_ copy: RemoteEditCopyState, server: RemoteEntry?, requestedPermissions: mode_t?,
                   timeConfirmed: Bool, timeRefused: Bool) {
        verified = copy
        file.reown(copy.identity)
        baseline = server
        baselineUnverified = server.map { !Self.matches($0, copy, comparingTime: timeConfirmed) } ?? false
        var notes = [L10n.string("edit.remote.uploaded", serverPath)]
        if timeRefused { notes.append(L10n.string("edit.remote.timeNotKept")) }
        if let requested = requestedPermissions, let found = server?.permissions, found & 0o777 != requested & 0o777 {
            notes.append(L10n.string("edit.remote.permissionsNotKept", String(found & 0o777, radix: 8), String(requested & 0o777, radix: 8)))
        }
        note = notes.joined(separator: " ")
        phase = .editing
        evaluateLocalCopy()
    }

    /// Called after the watcher saw a change: a saved copy asks once, however often it was saved.
    func evaluateLocalCopy() {
        guard let localURL, let verified, let current = RemoteEditCopyState.capture(at: localURL), current != verified else { return }
        switch phase {
        case .editing, .failed:
            phase = .changed
            note = nil
        default: break
        }
    }

    /// A link, folder or other item now has the file's name: it is never replaced by the upload.
    func refusal(for current: RemoteEntry?) -> RemoteEditError? {
        guard let current, current.isSymbolicLink || current.isDirectory || !current.isRegularFile else { return nil }
        return .notReplaceable(serverPath, localURL?.path ?? name)
    }

    /// Check the reported size and, only after SFTP fsetstat or FTP MFMT confirmed the
    /// local time, the reported modification time within two seconds (#258).
    private static func matches(_ server: RemoteEntry, _ copy: RemoteEditCopyState, comparingTime: Bool) -> Bool {
        guard server.isRegularFile, !server.isSymbolicLink, !server.isDirectory else { return false }
        if let size = server.size, size != copy.size { return false }
        // Some volumes round times, FAT to two seconds.
        if comparingTime, let modified = server.modified,
           abs(Int(modified.timeIntervalSince1970.rounded(.down)) - copy.modifiedSeconds) > 2 { return false }
        return true
    }

    func serverChange(_ current: RemoteEntry?) -> ServerChange? {
        guard let current else { return .missing }
        if baselineUnverified { return .changed }
        guard let baseline, baseline.size != nil || baseline.modified != nil else { return .unknown }
        return current.size == baseline.size && current.modified == baseline.modified ? nil : .changed
    }

    /// Only while the copy is still exactly as the app last verified it.
    var isUnchangedCopy: Bool {
        guard case .editing = phase, let localURL, let verified else { return false }
        return RemoteEditCopyState.capture(at: localURL) == verified
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
    }
}

/// The engine's conflict check before it writes, and its lookup right before the rename that
/// replaces the server file (#236): only the file the user agreed to replace, unchanged since it
/// was checked, is replaced.
private final class RemoteEditTargetCheck: @unchecked Sendable {
    private let expected: RemoteEntry?
    private let lock = NSLock()
    private var changed = false

    init(expected: RemoteEntry?) { self.expected = expected }

    var changedAgain: Bool { lock.withLock { changed } }

    func decide(_ found: RemoteEntry) -> CopyConflictDecision {
        CopyConflictDecision(choice: accepts(found) ? .replace : .cancel)
    }

    /// The same rule as `decide`; a missing file is a change too. Size and time count only as far
    /// as the server reports them.
    func accepts(_ found: RemoteEntry?) -> Bool {
        guard let expected, let found, found.isRegularFile, !found.isSymbolicLink,
              found.size == expected.size, found.modified == expected.modified else {
            lock.withLock { changed = true }
            return false
        }
        return true
    }
}

/// At most about ten progress reports a second from a transfer thread.
private final class RemoteEditProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval = 0

    func admits() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            guard now - last >= 0.1 else { return false }
            last = now
            return true
        }
    }
}

extension AppModel {
    /// F4 on one file in an FTP/FTPS/SFTP panel (#219): downloads it as F3 does, opens the copy in
    /// the editor that local F4 would choose and watches it for saves. Nothing is uploaded here.
    func editRemoteFile(_ entry: FileEntry) {
        guard !isQuitting, let service = remoteService(for: active), let account = RemoteEditSession.Account(panel: active),
              let connection = RemoteEditSession.Connection(panel: active),
              let location = active.sftpRemoteLocation ?? active.ftpRemoteLocation else { return }
        guard !entry.isSymbolicLink else {
            presentError(L10n.string("edit.remote.link", entry.name))
            return
        }
        guard !entry.isDirectory else { return }
        do { try RemotePath.validateName(entry.name) } catch {
            presentError(error.localizedDescription)
            return
        }
        let path = entry.url.path
        // The same login can see a different root on another connection. Keep each copy
        // with its original service so reopening a file never redirects a pending upload.
        if let existing = remoteEdits.first(where: {
            $0.account == account && $0.connection == connection && $0.matches(location, path: path)
        }) {
            if existing.localURL != nil { openRemoteEditCopy(existing) }
            return
        }
        let size: Int64? = if case .knownRegularFile(let size) = entry.selectionSize { size } else { nil }
        if let size, size > Self.remoteViewerSizeLimit {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("edit.remote.largeTitle", entry.name)
            alert.informativeText = L10n.string(
                "edit.remote.largeMessage",
                FileEntry.formattedSize(size),
                FileEntry.formattedSize(Self.remoteViewerSizeLimit)
            )
            alert.addButton(withTitle: L10n.string("viewer.remote.download"))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            guard Self.presentPrompt(alert) == .alertFirstButtonReturn, !isQuitting else { return }
        }
        let session = RemoteEditSession(name: entry.name, remotePath: path, location: location, service: service,
                                        file: RemoteViewerFile(root: remoteEditDirectory), total: size, account: account, connection: connection)
        addRemoteEdit(session)
        session.task = Task { [weak self] in await self?.downloadRemoteEdit(session) }
    }

    /// The next number after the open edits of the same account and path: a number stays with
    /// its edit and is never shared with another open one.
    func addRemoteEdit(_ session: RemoteEditSession) {
        session.model = self
        session.connectionNumber = (remoteEdits.filter { $0.isPeer(of: session) }.map(\.connectionNumber).max() ?? 0) + 1
        remoteEdits.append(session)
    }

    private func downloadRemoteEdit(_ session: RemoteEditSession) async {
        let throttle = RemoteEditProgressThrottle()
        let received: @Sendable (Int64) -> Void = { [weak session] bytes in
            guard throttle.admits() else { return }
            Task { @MainActor [weak session] in session?.reportDownloaded(bytes) }
        }
        do {
            let (url, server, copy) = try await Self.downloadEditCopy(service: session.service, path: session.remotePath,
                                                                      name: session.name, file: session.file, received: received)
            guard !Task.isCancelled, !isQuitting, remoteEdits.contains(where: { $0 === session }) else {
                session.file.discard()
                return
            }
            session.didDownload(to: url, server: server, copy: copy)
            session.watcher = RemoteEditWatcher(file: url) { [weak session] in session?.evaluateLocalCopy() }
            openRemoteEditCopy(session)
        } catch {
            session.stopWatching()
            remoteEdits.removeAll { $0 === session }
            let cancelled = Task.isCancelled || error is CancellationError || (error as? FTPConnectionError) == .cancelled
            if !cancelled { presentError(error.localizedDescription) }
        }
    }

    /// Looks the file up first: its state is what a later upload compares with. A link, folder or
    /// other item is refused. The download goes into a private folder (as F3, #198); any failure
    /// or cancellation removes what it wrote.
    private nonisolated static func downloadEditCopy(service: any RemoteTransferService, path: String, name: String,
                                                     file: RemoteViewerFile, received: @escaping @Sendable (Int64) -> Void)
        async throws -> (URL, RemoteEntry, RemoteEditCopyState) {
        do {
            try Task.checkCancellation()
            guard let server = try await service.stat(path) else { throw RemoteEditError.missing(name) }
            if server.isSymbolicLink { throw RemoteEditError.link(name) }
            guard server.isRegularFile, !server.isDirectory else { throw RemoteEditError.notFile(name) }
            let local = try file.prepare(named: name)
            try await NetworkTransferProgress.$current.withValue(received) {
                try await service.read(path, to: local, quarantine: service.quarantine)
            }
            try file.adopt(local)
            try Task.checkCancellation()
            guard let copy = RemoteEditCopyState.capture(at: local) else { throw ContentViewerError.sourceChanged }
            return (local, server, copy)
        } catch {
            file.discard()
            throw error
        }
    }

    /// The same choice of application as local F4 (`EditorApplicationChoice`).
    func openRemoteEditCopy(_ session: RemoteEditSession) {
        guard let url = session.localURL else { return }
        let application = EditorApplicationChoice.application(
            configuredEditorPath: sessionDefaults.string(forKey: "editorApplicationPath") ?? "",
            contentType: try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
            defaultTextEditor: { NSWorkspace.shared.urlForApplication(toOpen: .plainText) },
            defaultApplication: { NSWorkspace.shared.urlForApplication(toOpen: url) }
        )
        guard let application else { presentError(L10n.string("error.openItem", session.name)); return }
        editorOpener(url, application) { [weak self] message in self?.presentError(message) }
    }

    func revealRemoteEditCopy(_ session: RemoteEditSession) {
        guard let url = session.localURL else { return }
        fileRevealer(url)
    }

    /// Only after the user chose Upload. The server file is looked up again first: a changed or
    /// missing file needs an explicit Overwrite (Cancel is the default), and a link, folder or other
    /// item is never replaced. The upload goes through the transfer engine (temporary name, then
    /// rename) and, on SFTP, requests the remote file's permissions.
    func uploadRemoteEdit(_ session: RemoteEditSession) {
        guard !isQuitting, session.canUpload, let url = session.localURL,
              remoteEdits.contains(where: { $0 === session }) else { return }
        session.phase = .checking
        session.note = nil
        session.task = Task { [weak self] in await self?.runRemoteEditUpload(session, copy: url) }
    }

    private func runRemoteEditUpload(_ session: RemoteEditSession, copy url: URL) async {
        let service = session.service, path = session.remotePath
        var check: RemoteEditTargetCheck?
        do {
            guard let copy = RemoteEditCopyState.capture(at: url) else { throw RemoteEditError.copyMissing(url.path) }
            let current = try await service.stat(path)
            try Task.checkCancellation()
            if let refusal = session.refusal(for: current) { throw refusal }
            if let change = session.serverChange(current) {
                guard confirmRemoteEditOverwrite(session, change) else {
                    session.phase = .changed
                    return
                }
                try Task.checkCancellation()
                if change == .missing {
                    let parent = RemotePath.parent(path)
                    if let sibling = try await service.conflictingSibling(RemotePath.name(path), in: parent) {
                        throw RemoteEditError.unicodeRename(session.serverForm(of: RemotePath.child(parent, sibling)), url.path)
                    }
                    try Task.checkCancellation()
                }
            }
            let permissions = session.keepsPermissions ? (current?.permissions ?? session.baseline?.permissions) : nil
            let targetCheck = RemoteEditTargetCheck(expected: current)
            check = targetCheck
            var request = RemoteCopyRequest(service: service, uploading: true, paths: [url],
                                            target: try RemotePath.url(RemotePath.parent(path), at: session.location), location: session.location,
                                            localIdentities: [copy.identity], sourceTabID: session.id, destinationTabID: session.id)
            request.editedRemoteName = RemotePath.name(path)
            request.filePermissions = permissions
            request.replacedTargetCheck = { targetCheck.accepts($0) }
            session.phase = .uploading(sent: 0, total: copy.size)
            let throttle = RemoteEditProgressThrottle()
            let engine = RemoteTransferEngine(service: service)
            _ = try await engine.copy(request, runner: fileOperationRunner, progress: { [weak session] progress in
                guard throttle.admits() else { return }
                Task { @MainActor [weak session] in session?.reportUploaded(progress.completedBytes ?? 0) }
            }, conflict: { conflict in targetCheck.decide(conflict.destinationInfo) })
            let server = try? await service.stat(path)
            await session.didUpload(copy, server: server, requestedPermissions: permissions,
                                    timeConfirmed: engine.modificationTimesConfirmed, timeRefused: engine.modificationTimesNotKept)
        } catch {
            let message: String
            if let error = error as? RemoteEditError {
                message = error.localizedDescription
            } else if check?.changedAgain == true {
                // Found right before the rename, the staged upload stays on the server; found
                // before the write, nothing was written.
                let kept = (error as? RemoteCopyExecutionFailure)?.keptStagedPath.map { session.serverForm(of: $0) }
                message = RemoteEditError.changedDuringUpload(session.serverPath, keptUpload: kept).localizedDescription
            } else if Task.isCancelled || error is CancellationError || (error as? FTPConnectionError) == .cancelled
                        || (error as? RemoteCopyExecutionFailure)?.wasCancelled == true {
                message = L10n.string("edit.remote.cancelled")
            } else {
                message = L10n.string("edit.remote.failed", session.name, error.localizedDescription)
            }
            session.phase = .failed(message)
        }
    }

    /// Cancel is the first button, so Return and Enter never overwrite.
    private func confirmRemoteEditOverwrite(_ session: RemoteEditSession, _ change: RemoteEditSession.ServerChange) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch change {
        case .missing:
            alert.messageText = L10n.string("edit.remote.missingTitle", session.serverPath)
            alert.informativeText = L10n.string("edit.remote.missingMessage")
        case .changed, .unknown:
            alert.messageText = L10n.string("edit.remote.changedTitle", session.serverPath)
            alert.informativeText = L10n.string(change == .changed ? "edit.remote.changedMessage" : "edit.remote.unknownMessage")
        }
        // NSAlert gives a Cancel button Escape; Return must cancel too, never overwrite.
        alert.addButton(withTitle: L10n.string("dialog.cancel")).keyEquivalent = "\r"
        let overwrite = alert.addButton(withTitle: L10n.string(change == .missing ? "edit.remote.upload" : "edit.remote.overwrite"))
        overwrite.hasDestructiveAction = true
        overwrite.keyEquivalent = ""
        return Self.presentPrompt(alert) == .alertSecondButtonReturn
    }

    /// Ends one edit. An unchanged copy is removed; a copy with changes that were not uploaded
    /// is removed only after the user confirms, otherwise it stays.
    func closeRemoteEdit(_ session: RemoteEditSession) {
        guard remoteEdits.contains(where: { $0 === session }), !session.isTransferring else { return }
        if case .downloading = session.phase {
            session.task?.cancel()
            endRemoteEdit(session)
            session.file.discard()
            return
        }
        session.evaluateLocalCopy()
        if session.isUnchangedCopy {
            endRemoteEdit(session)
            session.file.discard()
            return
        }
        guard session.hasUnuploadedChanges else {
            // The copy is gone or is no regular file any more: nothing of it is removed.
            endRemoteEdit(session)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.string("edit.remote.discardTitle", session.name)
        alert.informativeText = L10n.string("edit.remote.discardMessage", session.serverPath)
        alert.addButton(withTitle: L10n.string("dialog.cancel")).keyEquivalent = "\r"
        let discard = alert.addButton(withTitle: L10n.string("edit.remote.discardAction"))
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
        guard Self.presentPrompt(alert) == .alertSecondButtonReturn, !session.isTransferring,
              let url = session.localURL else { return }
        endRemoteEdit(session)
        // The user chose to discard what is there now: that regular file, in the private folder.
        if let current = RemoteEditCopyState.capture(at: url) { session.file.reown(current.identity) }
        session.file.discard()
    }

    private func endRemoteEdit(_ session: RemoteEditSession) {
        session.stopWatching()
        remoteEdits.removeAll { $0 === session }
    }

    /// The copies that quitting keeps because their changes were not uploaded.
    var unuploadedRemoteEditCopies: [String] {
        remoteEdits.filter(\.hasUnuploadedChanges).compactMap { $0.localURL?.path }
    }

    var remoteEditUploadTasks: [Task<Void, Never>] {
        remoteEdits.filter(\.isTransferring).compactMap(\.task)
    }

    func cancelRemoteEditsForQuit() {
        for session in remoteEdits { session.task?.cancel() }
    }

    /// At quit: downloads stop and leave nothing; a copy still as last verified is removed like the
    /// F3 copies (identity checked); a changed copy stays where it is.
    func discardRemoteEditCopiesForQuit() {
        for session in remoteEdits {
            session.stopWatching()
            session.task?.cancel()
            if case .downloading = session.phase {
                session.file.discard(includingPartialDownloads: true)
            } else if session.isUnchangedCopy {
                session.file.discard()
            }
        }
    }
}

/// The edits in the main window. Its question about uploading does not block the app.
struct RemoteEditStrip: View {
    let model: AppModel

    var body: some View {
        if !model.remoteEdits.isEmpty {
            VStack(spacing: 4) {
                ForEach(model.remoteEdits) { session in
                    RemoteEditRow(session: session, model: model)
                }
            }
            .padding(.horizontal, 5)
        }
    }
}

private struct RemoteEditRow: View {
    let session: RemoteEditSession
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(session.rowMessage)
                    .lineLimit(2)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if let fraction {
                ProgressView(value: fraction).frame(width: 100)
            } else if isBusy {
                ProgressView().controlSize(.small)
            }
            buttons
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var buttons: some View {
        switch session.phase {
        case .downloading:
            Button(L10n.string("dialog.cancel")) { model.closeRemoteEdit(session) }
        case .editing:
            Button(L10n.string("edit.remote.open")) { model.openRemoteEditCopy(session) }
            Button(L10n.string("context.showInFinder")) { model.revealRemoteEditCopy(session) }
            Button(L10n.string("edit.remote.done")) { model.closeRemoteEdit(session) }
        case .changed, .failed:
            Button(L10n.string(isFailure ? "edit.remote.uploadAgain" : "edit.remote.upload")) { model.uploadRemoteEdit(session) }
            Button(L10n.string("context.showInFinder")) { model.revealRemoteEditCopy(session) }
            Button(L10n.string("edit.remote.discard")) { model.closeRemoteEdit(session) }
        case .checking, .uploading:
            Button(L10n.string("dialog.cancel")) { session.task?.cancel() }
        }
    }

    private var isFailure: Bool { if case .failed = session.phase { true } else { false } }
    private var isWarning: Bool {
        switch session.phase {
        case .changed, .failed: true
        default: false
        }
    }
    private var isBusy: Bool {
        switch session.phase {
        case .downloading, .checking, .uploading: true
        default: false
        }
    }

    private var symbol: String {
        switch session.phase {
        case .downloading: "arrow.down.circle"
        case .editing: "pencil"
        case .changed: "square.and.arrow.up"
        case .checking, .uploading: "arrow.up.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private var fraction: Double? {
        switch session.phase {
        case .downloading(let received, let total?) where total > 0: min(1, Double(received) / Double(total))
        case .uploading(let sent, let total) where total > 0: min(1, Double(sent) / Double(total))
        default: nil
        }
    }

    private var detail: String? {
        switch session.phase {
        case .editing: session.note
        case .changed:
            session.keepsPermissions ? nil : L10n.string("edit.remote.ftpPermissions")
        case .failed: session.localURL.map { L10n.string("edit.remote.copyLocation", $0.path) }
        default: nil
        }
    }
}
