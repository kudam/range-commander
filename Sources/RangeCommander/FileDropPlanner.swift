import AppKit
import Foundation

struct FileTableDropEndpoint: Equatable, Sendable {
    let panelID: PanelID
    let tabID: UUID
    let directory: URL
    let capability: FileExportCapability
}

struct InternalFileDropSource: Equatable, Sendable {
    let panelID: PanelID
    let tabID: UUID
    let directory: URL
    let capability: FileExportCapability
    let url: URL
    let identity: FileObjectIdentity
}

enum InternalFileDropAction: Equatable, Sendable {
    case copy
    case move

    var operationKind: FileOperationProgress.Kind { self == .copy ? .copy : .move }
    var dragOperation: NSDragOperation { self == .copy ? .copy : .move }
}

struct InternalFileDropRequest: Equatable, Sendable {
    let action: InternalFileDropAction
    let sourcePanelID: PanelID
    let sourceTabID: UUID
    let sources: [InternalFileDropSource]
    let targetPanelID: PanelID
    let targetTabID: UUID
    let targetDirectory: URL
    let targetIdentity: FileObjectIdentity

    var sourceURLs: [URL] { sources.map(\.url) }
    var sourceIdentities: [FileObjectIdentity] { sources.map(\.identity) }
}

/// Checked items and target of a drag between panels, before the modifier keys choose copy or move.
struct InternalFileDropValidation: Equatable, Sendable {
    let sources: [InternalFileDropSource]
    let target: FileTableDropEndpoint
    let targetDirectory: URL
    let targetIdentity: FileObjectIdentity
}

struct ExternalFileDropRequest: Equatable, Sendable {
    let sourceURLs: [URL]
    let sourceIdentities: [FileObjectIdentity]
    let targetPanelID: PanelID
    let targetTabID: UUID
    let targetDirectory: URL
    let targetIdentity: FileObjectIdentity
}

enum FilePanelDropRequest: Equatable, Sendable {
    case internalFiles(InternalFileDropRequest)
    case externalFiles(ExternalFileDropRequest)

    var dragOperation: NSDragOperation {
        switch self {
        case .internalFiles(let request): request.action.dragOperation
        case .externalFiles: .copy
        }
    }

    var targetPanelID: PanelID {
        switch self {
        case .internalFiles(let request): request.targetPanelID
        case .externalFiles(let request): request.targetPanelID
        }
    }

    var targetTabID: UUID {
        switch self {
        case .internalFiles(let request): request.targetTabID
        case .externalFiles(let request): request.targetTabID
        }
    }
}

/// Why Command-C, a paste or a drag between panels leaves the items alone. Each case names the item.
enum FileTransferRefusal: Error, Equatable, Sendable {
    /// The drop changes nothing or does not apply here, for example into the item's own folder.
    case notApplicable
    case unavailable(String)
    case changed(String)
    case unsupportedKind(String)
    case overlapping(String)
    case intoItself(String)
    case destinationUnavailable(String)

    /// Nil for a refusal that is not explained, because nothing was meant to happen.
    var message: String? {
        switch self {
        case .notApplicable: nil
        case .unavailable(let name): L10n.string("transfer.refusal.unavailable", name)
        case .changed(let name): L10n.string("transfer.refusal.changed", name)
        case .unsupportedKind(let name): L10n.string("transfer.refusal.unsupportedKind", name)
        case .overlapping(let name): L10n.string("transfer.refusal.overlapping", name)
        case .intoItself(let name): L10n.string("transfer.refusal.intoItself", name)
        case .destinationUnavailable(let name): L10n.string("transfer.refusal.destination", name)
        }
    }
}

struct FileDropModifiers: Equatable {
    var command = false
    var option = false
}

enum FileDropPlanner {
    static func physicalSystemAliasURL(_ url: URL) -> URL {
        let path = url.path
        let physicalPath: String
        if path == "/var" || path.hasPrefix("/var/") || path == "/tmp" || path.hasPrefix("/tmp/") {
            physicalPath = "/private" + path
        } else {
            physicalPath = path
        }
        var components = URLComponents()
        components.scheme = "file"
        components.path = physicalPath
        return components.url ?? url
    }

    static func targetDirectory(
        proposedRow: Int,
        entries: [FileEntry],
        showsParentRow: Bool,
        currentDirectory: URL
    ) -> URL? {
        let rowOffset = showsParentRow ? 1 : 0
        guard proposedRow >= 0, proposedRow < entries.count + rowOffset else {
            return currentDirectory
        }
        let entryIndex = proposedRow - rowOffset
        guard entries.indices.contains(entryIndex), entries[entryIndex].isDirectory else { return nil }
        return entries[entryIndex].url
    }

    static func resolveAction(
        sourceCapabilities: [FileExportCapability],
        sameKnownVolume: Bool,
        modifiers: FileDropModifiers,
        sourceOperationMask: NSDragOperation
    ) -> InternalFileDropAction? {
        guard !sourceCapabilities.isEmpty,
              sourceCapabilities.allSatisfy({ $0 != .unavailable }),
              !(modifiers.command && modifiers.option) else { return nil }
        let containsSMB = sourceCapabilities.contains(.mountedSMB)
        let action: InternalFileDropAction
        if modifiers.option {
            action = .copy
        } else if modifiers.command {
            guard !containsSMB else { return nil }
            action = .move
        } else if containsSMB {
            action = .copy
        } else {
            action = sameKnownVolume ? .move : .copy
        }
        return sourceOperationMask.contains(action.dragOperation) ? action : nil
    }

    static func makeRequest(
        sources: [InternalFileDropSource],
        target: FileTableDropEndpoint,
        targetDirectory: URL,
        modifiers: FileDropModifiers,
        sourceOperationMask: NSDragOperation
    ) -> InternalFileDropRequest? {
        try? plan(sources: sources, target: target, targetDirectory: targetDirectory,
                  modifiers: modifiers, sourceOperationMask: sourceOperationMask).get()
    }

    /// A drag between panels, or why it is refused. Folders reached through a link are used by their
    /// real path, while a dragged link stays a link and is never resolved.
    static func plan(
        sources: [InternalFileDropSource],
        target: FileTableDropEndpoint,
        targetDirectory: URL,
        modifiers: FileDropModifiers,
        sourceOperationMask: NSDragOperation
    ) -> Result<InternalFileDropRequest, FileTransferRefusal> {
        guard !modifiers.command || !modifiers.option else { return .failure(.notApplicable) }
        return validate(sources: sources, target: target, targetDirectory: targetDirectory).flatMap {
            request(from: $0, modifiers: modifiers, sourceOperationMask: sourceOperationMask)
        }
    }

    /// The file-system checks of a drag between panels, without the action. The action follows the
    /// modifier keys and the source's operation mask, which can change while the drag is over one
    /// target, so `request(from:modifiers:sourceOperationMask:)` resolves it separately.
    static func validate(
        sources: [InternalFileDropSource],
        target: FileTableDropEndpoint,
        targetDirectory: URL
    ) -> Result<InternalFileDropValidation, FileTransferRefusal> {
        guard !sources.isEmpty,
              target.capability == .localFilesystem,
              targetDirectory.isFileURL else { return .failure(.notApplicable) }
        guard let realTarget = realFolderURL(targetDirectory),
              let targetIdentity = try? FileObjectIdentity.capture(at: realTarget),
              targetIdentity.kind == mode_t(S_IFDIR),
              targetIdentity.device != 0 else {
            return .failure(.destinationUnavailable(targetDirectory.lastPathComponent))
        }

        let first = sources[0]
        guard sources.allSatisfy({ source in
                  source.panelID == first.panelID
                      && source.tabID == first.tabID
                      && source.directory.path == first.directory.path
                      && source.capability == first.capability
                      && source.capability != .unavailable
                      && source.url.isFileURL
                      && source.url.lastPathComponent != "."
                      && source.url.lastPathComponent != ".."
              }) else { return .failure(.notApplicable) }
        guard let sourceDirectory = realFolderURL(first.directory) else {
            return .failure(.unavailable(first.directory.lastPathComponent))
        }
        var normalized: [InternalFileDropSource] = []
        for source in sources {
            guard let url = realParentURL(source.url) else { return .failure(.unavailable(source.url.lastPathComponent)) }
            guard url.deletingLastPathComponent().path == sourceDirectory.path else { return .failure(.notApplicable) }
            normalized.append(InternalFileDropSource(panelID: source.panelID, tabID: source.tabID,
                                                     directory: sourceDirectory, capability: source.capability,
                                                     url: url, identity: source.identity))
        }
        if let refusal = transferRefusal(urls: normalized.map(\.url), identities: normalized.map(\.identity),
                                         targetDirectory: realTarget, allowSameParent: false) {
            return .failure(refusal)
        }
        return .success(InternalFileDropValidation(sources: normalized, target: target,
                                                   targetDirectory: realTarget, targetIdentity: targetIdentity))
    }

    /// The action for checked items, from the current modifier keys and operation mask. No file-system access.
    static func request(
        from validation: InternalFileDropValidation,
        modifiers: FileDropModifiers,
        sourceOperationMask: NSDragOperation
    ) -> Result<InternalFileDropRequest, FileTransferRefusal> {
        let sources = validation.sources
        let sameVolume = sources.allSatisfy {
            $0.identity.device != 0 && $0.identity.device == validation.targetIdentity.device
        }
        guard let first = sources.first, let action = resolveAction(
            sourceCapabilities: sources.map(\.capability),
            sameKnownVolume: sameVolume,
            modifiers: modifiers,
            sourceOperationMask: sourceOperationMask
        ) else { return .failure(.notApplicable) }
        return .success(InternalFileDropRequest(
            action: action,
            sourcePanelID: first.panelID,
            sourceTabID: first.tabID,
            sources: sources,
            targetPanelID: validation.target.panelID,
            targetTabID: validation.target.tabID,
            targetDirectory: validation.targetDirectory,
            targetIdentity: validation.targetIdentity
        ))
    }

    /// Kinds that Command-C, a paste and a drag between panels copy or move. A link is copied or
    /// moved as itself.
    static let transferableKinds: Set<mode_t> = [mode_t(S_IFREG), mode_t(S_IFDIR), mode_t(S_IFLNK)]

    /// The folder that `url` leads to, without links in its path. Nil if it is not available.
    static func realFolderURL(_ url: URL) -> URL? {
        let physical = physicalSystemAliasURL(url)
        if hasNoSymlinkComponents(physical, includingLeaf: true) { return physical }
        return try? RealFolder.capture(at: physical).url
    }

    /// The same name in the real folder that its parent leads to. The item itself is never resolved,
    /// so a link stays a link.
    static func realParentURL(_ url: URL) -> URL? {
        let physical = physicalSystemAliasURL(url)
        let name = physical.lastPathComponent
        guard url.isFileURL, physical.path != "/", !name.isEmpty, name != ".", name != "..",
              let folder = realFolderURL(physical.deletingLastPathComponent()) else { return nil }
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    /// Checks items in folders without links, and a target folder without links, for a copy or a
    /// move. Each item must still be the one that was selected. Nil if nothing refuses them.
    static func transferRefusal(
        urls: [URL],
        identities: [FileObjectIdentity],
        targetDirectory: URL,
        allowSameParent: Bool
    ) -> FileTransferRefusal? {
        guard !urls.isEmpty, urls.count == identities.count else { return .notApplicable }
        var paths = Set<String>()
        for (url, identity) in zip(urls, identities) {
            let name = url.lastPathComponent
            guard let current = try? FileObjectIdentity.capture(at: url) else { return .unavailable(name) }
            guard current == identity,
                  hasNoSymlinkComponents(url.deletingLastPathComponent(), includingLeaf: true) else { return .changed(name) }
            guard transferableKinds.contains(identity.kind), identity.device != 0 else { return .unsupportedKind(name) }
            guard paths.insert(url.path).inserted else { return .overlapping(name) }
        }
        let targetPath = targetDirectory.path
        // Looking for the item inside each folder would cost the square of their number (#278).
        let overlaps = urls.map(\.path).containsPathBelowAnother()
        for (url, identity) in zip(urls, identities) {
            if targetPath == url.path
                || (!allowSameParent && targetPath == url.deletingLastPathComponent().path) { return .notApplicable }
            guard identity.kind == mode_t(S_IFDIR) else { continue }
            if targetPath.isPath(below: url.path) { return .intoItself(url.lastPathComponent) }
            if overlaps, let inside = urls.first(where: { $0.path.isPath(below: url.path) }) {
                return .overlapping(inside.lastPathComponent)
            }
        }
        return nil
    }

    static func hasNoSymlinkComponents(_ url: URL, includingLeaf: Bool) -> Bool {
        guard url.isFileURL else { return false }
        let normalized = physicalSystemAliasURL(url)
        guard normalized.path.hasPrefix("/") else { return false }
        let pathToCheck = includingLeaf ? normalized : normalized.deletingLastPathComponent()
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        let components = pathToCheck.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component)
            var info = stat()
            guard current.path.withCString({ lstat($0, &info) }) == 0,
                  (info.st_mode & S_IFMT) != S_IFLNK else { return false }
            if index < components.count - 1, (info.st_mode & S_IFMT) != S_IFDIR { return false }
        }
        return true
    }

    static func isSameOrDescendantTarget(_ target: URL, of source: InternalFileDropSource) -> Bool {
        let normalizedTarget = physicalSystemAliasURL(target.standardizedFileURL)
        let normalizedSource = physicalSystemAliasURL(source.url.standardizedFileURL)
        let normalizedSourceDirectory = physicalSystemAliasURL(source.directory.standardizedFileURL)
        let targetPath = normalizedTarget.path
        let sourcePath = normalizedSource.path
        let sourceParent = normalizedSource.deletingLastPathComponent().path
        if targetPath == sourcePath || targetPath == sourceParent || targetPath == normalizedSourceDirectory.path { return true }
        return source.identity.kind == mode_t(S_IFDIR) && targetPath.isPath(below: sourcePath)
    }
}

enum ExternalFileDropPlanner {
    static func sourceURLs(from pasteboard: NSPasteboard) -> [URL]? {
        let items = pasteboard.pasteboardItems ?? []
        guard !items.isEmpty,
              !items.contains(where: {
                  $0.types.contains(InternalFileDragRegistry.pasteboardType)
                      || $0.types.contains(FileClipboard.ownershipType)
              }) else { return nil }

        guard items.allSatisfy({ $0.types.contains(.fileURL) }),
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [NSURL],
        urls.count == items.count,
        !urls.isEmpty else { return nil }
        let paths = urls.compactMap(\.filePathURL)
        return paths.count == urls.count ? paths : nil
    }

    static func makeRequest(
        from pasteboard: NSPasteboard,
        target: FileTableDropEndpoint,
        targetDirectory: URL,
        modifiers: FileDropModifiers,
        sourceOperationMask: NSDragOperation
    ) -> ExternalFileDropRequest? {
        guard !modifiers.command,
              target.capability == .localFilesystem,
              sourceOperationMask.contains(.copy),
              let urls = sourceURLs(from: pasteboard) else { return nil }
        return makeRequest(urls: urls, target: target, targetDirectory: targetDirectory)
    }

    static func makeRequest(
        urls: [URL],
        target: FileTableDropEndpoint,
        targetDirectory: URL
    ) -> ExternalFileDropRequest? {
        makeRequest(urls: urls, target: target, targetDirectory: targetDirectory, allowSameParent: false)
    }

    static func makeRequest(
        urls: [URL],
        target: FileTableDropEndpoint,
        targetDirectory: URL,
        allowSameParent: Bool
    ) -> ExternalFileDropRequest? {
        let urls = urls.map(FileDropPlanner.physicalSystemAliasURL)
        let targetDirectory = FileDropPlanner.physicalSystemAliasURL(targetDirectory)
        guard !urls.isEmpty,
              target.capability == .localFilesystem,
              targetDirectory.isFileURL,
              let targetIdentity = try? FileObjectIdentity.capture(at: targetDirectory),
              targetIdentity.kind == mode_t(S_IFDIR),
              targetIdentity.device != 0,
              FileDropPlanner.hasNoSymlinkComponents(targetDirectory, includingLeaf: true) else { return nil }

        var identities: [FileObjectIdentity] = []
        var uniquePaths = Set<String>()
        for url in urls {
            guard url.isFileURL,
                  FileDropPlanner.hasNoSymlinkComponents(url, includingLeaf: true),
                  let identity = try? FileObjectIdentity.capture(at: url),
                  [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(identity.kind),
                  identity.device != 0,
                  identity.matches(at: url),
                  FileDropPlanner.hasNoSymlinkComponents(url.deletingLastPathComponent(), includingLeaf: true),
                  uniquePaths.insert(url.path).inserted else { return nil }
            identities.append(identity)
        }

        let overlaps = urls.map(\.path).containsPathBelowAnother()
        for firstIndex in urls.indices {
            let first = urls[firstIndex].path
            if targetDirectory.path == first
                || (!allowSameParent && targetDirectory.path == urls[firstIndex].deletingLastPathComponent().path) {
                return nil
            }
            if identities[firstIndex].kind == mode_t(S_IFDIR),
               targetDirectory.path.isPath(below: first) { return nil }
            guard overlaps, identities[firstIndex].kind == mode_t(S_IFDIR) else { continue }
            for secondIndex in urls.indices where secondIndex != firstIndex {
                if urls[secondIndex].path.isPath(below: first) { return nil }
            }
        }

        return ExternalFileDropRequest(
            sourceURLs: urls,
            sourceIdentities: identities,
            targetPanelID: target.panelID,
            targetTabID: target.tabID,
            targetDirectory: targetDirectory,
            targetIdentity: targetIdentity
        )
    }
}

enum InternalFileDragRegistry {
    static let pasteboardType = NSPasteboard.PasteboardType("com.rangecommander.internal-file-drop")
    @MainActor
    private static var sources: [UUID: (InternalFileDropSource, Date)] = [:]

    @MainActor
    static func register(_ source: InternalFileDropSource) -> UUID {
        pruneExpired()
        let token = UUID()
        sources[token] = (source, Date())
        return token
    }

    @MainActor
    static func source(for token: UUID) -> InternalFileDropSource? {
        pruneExpired()
        return sources[token]?.0
    }

    @MainActor
    static func remove(_ tokens: Set<UUID>) {
        for token in tokens { sources.removeValue(forKey: token) }
    }

    @MainActor
    private static func pruneExpired() {
        let expiry = Date().addingTimeInterval(-120)
        sources = sources.filter { $0.value.1 >= expiry }
    }
}
