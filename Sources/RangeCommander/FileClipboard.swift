import AppKit
import Foundation

enum ClipboardFileOperation: Equatable, Sendable {
    case copy
    case move
}

struct ClipboardFileOperationRequest: Equatable, Sendable {
    let operation: ClipboardFileOperation
    let sourceURLs: [URL]
    let sourceIdentities: [FileObjectIdentity]
    let targetDirectory: URL
    let targetIdentity: FileObjectIdentity
    let ownershipID: UUID?
    let pasteboardIdentity: String
    let pasteboardChangeCount: Int
    let entryIDs: [UUID]
    let reservationID: UUID?
    let duplicatesInPlace: Bool

    init(
        operation: ClipboardFileOperation,
        sourceURLs: [URL],
        sourceIdentities: [FileObjectIdentity],
        targetDirectory: URL,
        targetIdentity: FileObjectIdentity,
        ownershipID: UUID?,
        pasteboardIdentity: String,
        pasteboardChangeCount: Int,
        entryIDs: [UUID],
        reservationID: UUID?,
        duplicatesInPlace: Bool = false
    ) {
        self.operation = operation
        self.sourceURLs = sourceURLs
        self.sourceIdentities = sourceIdentities
        self.targetDirectory = targetDirectory
        self.targetIdentity = targetIdentity
        self.ownershipID = ownershipID
        self.pasteboardIdentity = pasteboardIdentity
        self.pasteboardChangeCount = pasteboardChangeCount
        self.entryIDs = entryIDs
        self.reservationID = reservationID
        self.duplicatesInPlace = duplicatesInPlace
    }
}

enum FileClipboardError: LocalizedError {
    case noSelection
    case unsupportedItems
    case staleContents
    case moveUnavailable
    case refused(FileTransferRefusal)

    var errorDescription: String? {
        switch self {
        case .noSelection: L10n.string("clipboard.error.noSelection")
        case .unsupportedItems: L10n.string("clipboard.error.unsupported")
        case .staleContents: L10n.string("clipboard.error.stale")
        case .moveUnavailable: L10n.string("clipboard.error.moveUnavailable")
        case .refused(let refusal): refusal.message ?? L10n.string("clipboard.error.unsupported")
        }
    }
}

/// File URL clipboard interop with Finder. Move authority exists only in this
/// process and is tied to the precise pasteboard generation and ordered URLs.
@MainActor
enum FileClipboard {
    nonisolated static let ownershipType = NSPasteboard.PasteboardType("com.rangecommander.file-clipboard-owner")
    nonisolated static let entryType = NSPasteboard.PasteboardType("com.rangecommander.file-clipboard-entry")

    private struct Entry: Equatable {
        let id: UUID
        let url: URL
        let representation: String
        let identity: FileObjectIdentity
    }

    private struct Generation {
        let ownerID: UUID
        let pasteboardIdentity: String
        let changeCount: Int
        let entries: [Entry]
        var states: [UUID: EntryState]
    }

    private enum EntryState: Equatable {
        case available
        case reserved(UUID)
        case consumed
        case invalidated
    }

    private static var generations: [String: Generation] = [:]

    /// Items in a folder opened through a link are put on the clipboard with the real path of that
    /// folder. A selected link stays a link: it is never resolved.
    static func copy(_ urls: [URL], to pasteboard: NSPasteboard = .general) throws {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { throw FileClipboardError.unsupportedItems }
        let (normalized, identities) = try transferableItems(urls)
        guard Set(normalized.map(\.path)).count == normalized.count else { throw FileClipboardError.unsupportedItems }

        let id = UUID()
        let entries = zip(normalized, identities).map { url, identity in
            (UUID(), url, identity)
        }
        let items = entries.map { entryID, url, _ in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setString(id.uuidString, forType: ownershipType)
            item.setString(entryID.uuidString, forType: entryType)
            return item
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(items) else { throw FileClipboardError.unsupportedItems }
        let representations = items.compactMap { $0.string(forType: .fileURL) }
        guard representations.count == normalized.count else { throw FileClipboardError.unsupportedItems }
        let boardID = identity(of: pasteboard)
        generations[boardID] = Generation(
            ownerID: id,
            pasteboardIdentity: boardID,
            changeCount: pasteboard.changeCount,
            entries: zip(entries, representations).map { tuple, representation in
                Entry(id: tuple.0, url: tuple.1.standardizedFileURL, representation: representation, identity: tuple.2)
            },
            states: Dictionary(uniqueKeysWithValues: entries.map { ($0.0, .available) })
        )
    }

    static func request(
        from pasteboard: NSPasteboard = .general,
        target: FileTableDropEndpoint,
        operation: ClipboardFileOperation
    ) throws -> ClipboardFileOperationRequest {
        guard !target.directory.path.isEmpty,
              target.capability == .localFilesystem,
              target.directory.isFileURL else { throw FileManagerError.unsafeDestination(target.directory) }
        let items = pasteboard.pasteboardItems ?? []
        let promiseTypes = Set(NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:)))
        guard !items.isEmpty,
              items.allSatisfy({ item in
                  item.types.contains(.fileURL) && item.types.allSatisfy({ !promiseTypes.contains($0) })
              }),
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == items.count else { throw FileClipboardError.noSelection }

        let ownerValues = items.map { $0.string(forType: ownershipType) }
        let hasOwnedClipboardTypes = items.contains { item in
            item.types.contains(ownershipType) || item.types.contains(entryType)
        }
        let ownershipID: UUID?
        var identities: [FileObjectIdentity]
        var entryIDs: [UUID] = []
        var ownedAvailableEntries: [Entry]?
        var importedURLs: [URL] = []
        let pasteboardID = identity(of: pasteboard)
        let representations = items.compactMap { $0.string(forType: .fileURL) }
        let rawEntryIDs = items.compactMap { $0.string(forType: entryType) }
        let parsedEntryIDs = rawEntryIDs.compactMap(UUID.init(uuidString:))
        let generation = generations[pasteboardID]
        if hasOwnedClipboardTypes {
            guard ownerValues.allSatisfy({ $0 != nil }),
                  let marker = ownerValues.first ?? nil,
                  let parsedID = UUID(uuidString: marker),
                  ownerValues.allSatisfy({ $0 == marker }),
                  let generation,
                  generation.ownerID == parsedID,
                  generation.pasteboardIdentity == pasteboardID,
                  generation.changeCount == pasteboard.changeCount,
                  generation.entries.map(\.representation) == representations,
                  rawEntryIDs.count == items.count,
                  parsedEntryIDs.count == items.count,
                  parsedEntryIDs.count == items.count,
                  Set(parsedEntryIDs).count == parsedEntryIDs.count,
                  generation.entries.map(\.id) == parsedEntryIDs,
                  generation.entries.map({ clipboardPath($0.url) }) == urls.map(clipboardPath) else {
                throw FileClipboardError.staleContents
            }
            entryIDs = parsedEntryIDs
            ownershipID = parsedID
            let availableEntries = zip(generation.entries, parsedEntryIDs).filter { _, entryID in
                generation.states[entryID] == .available
            }.map(\.0)
            guard !availableEntries.isEmpty else { throw FileClipboardError.noSelection }
            ownedAvailableEntries = availableEntries
            identities = availableEntries.map(\.identity)
            entryIDs = availableEntries.map(\.id)
            let availableURLs = availableEntries.map(\.url)
            guard zip(availableURLs, identities).allSatisfy({ url, sourceIdentity in
                sourceIdentity.matches(at: url)
            }) else { throw FileClipboardError.staleContents }
            identities = availableEntries.map(\.identity)
        } else {
            guard operation == .copy else { throw FileClipboardError.moveUnavailable }
            ownershipID = nil
            (importedURLs, identities) = try transferableItems(urls)
        }

        let sourceURLs = (ownedAvailableEntries?.map(\.url) ?? importedURLs).map {
            FileDropPlanner.physicalSystemAliasURL($0.standardizedFileURL)
        }
        guard let targetDirectory = FileDropPlanner.realFolderURL(target.directory),
              let targetIdentity = try? FileObjectIdentity.capture(at: targetDirectory),
              targetIdentity.kind == mode_t(S_IFDIR),
              targetIdentity.device != 0 else {
            throw FileClipboardError.refused(.destinationUnavailable(target.directory.lastPathComponent))
        }
        let duplicatesInPlace = operation == .copy
            && !sourceURLs.isEmpty
            && sourceURLs.allSatisfy { $0.deletingLastPathComponent().path == targetDirectory.path }
        switch FileDropPlanner.transferRefusal(urls: sourceURLs, identities: identities,
                                               targetDirectory: targetDirectory, allowSameParent: duplicatesInPlace) {
        case nil: break
        case .notApplicable?: throw FileClipboardError.unsupportedItems
        case let refusal?: throw FileClipboardError.refused(refusal)
        }
        return ClipboardFileOperationRequest(
            operation: operation,
            sourceURLs: sourceURLs,
            sourceIdentities: identities,
            targetDirectory: targetDirectory,
            targetIdentity: targetIdentity,
            ownershipID: ownershipID,
            pasteboardIdentity: pasteboardID,
            pasteboardChangeCount: pasteboard.changeCount,
            entryIDs: entryIDs,
            reservationID: nil,
            duplicatesInPlace: duplicatesInPlace
        )
    }

    static func reserveMove(_ request: ClipboardFileOperationRequest, pasteboard: NSPasteboard) -> ClipboardFileOperationRequest? {
        guard request.operation == .move, let ownerID = request.ownershipID,
              request.pasteboardIdentity == identity(of: pasteboard),
              request.pasteboardChangeCount == pasteboard.changeCount,
              var generation = generations[request.pasteboardIdentity], generation.ownerID == ownerID,
              generation.changeCount == pasteboard.changeCount,
              matchesSnapshot(generation, pasteboard: pasteboard),
              request.entryIDs.allSatisfy({ generation.states[$0] == .available }),
              request.entryIDs.count == request.sourceURLs.count,
              request.entryIDs.count == request.sourceIdentities.count,
              let selectedEntries = entries(generation, ids: request.entryIDs),
              selectedEntries.map({ clipboardPath($0.url) }) == request.sourceURLs.map(clipboardPath),
              selectedEntries.map(\.identity) == request.sourceIdentities else { return nil }
        let reservationID = UUID()
        for entryID in request.entryIDs { generation.states[entryID] = .reserved(reservationID) }
        generations[request.pasteboardIdentity] = generation
        return ClipboardFileOperationRequest(operation: request.operation, sourceURLs: request.sourceURLs,
            sourceIdentities: request.sourceIdentities, targetDirectory: request.targetDirectory,
            targetIdentity: request.targetIdentity, ownershipID: ownerID,
            pasteboardIdentity: request.pasteboardIdentity, pasteboardChangeCount: request.pasteboardChangeCount,
            entryIDs: request.entryIDs, reservationID: reservationID)
    }

    static func releaseReservation(_ request: ClipboardFileOperationRequest, invalidate: Bool) {
        updateReservation(request) { _ in invalidate ? .invalidated : .available }
    }

    /// Skipped items did not move, so they can be pasted again. The results have the order of the request.
    static func completeReservation(_ request: ClipboardFileOperationRequest, results: [CopyItemResult] = []) {
        let isComplete = results.count == request.entryIDs.count
        updateReservation(request) { isComplete && results[$0].outcome == .skipped ? .available : .consumed }
    }

    private static func updateReservation(_ request: ClipboardFileOperationRequest, newState: (Int) -> EntryState) {
        guard let ownerID = request.ownershipID, let reservationID = request.reservationID,
              var generation = generations[request.pasteboardIdentity], generation.ownerID == ownerID else { return }
        for (index, entryID) in request.entryIDs.enumerated()
        where generation.states[entryID] == .reserved(reservationID) {
            generation.states[entryID] = newState(index)
        }
        generations[request.pasteboardIdentity] = generation
    }

    private static func matchesSnapshot(_ generation: Generation, pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems else { return false }
        return items.count == generation.entries.count
            && items.compactMap({ $0.string(forType: ownershipType) }) == Array(repeating: generation.ownerID.uuidString, count: items.count)
            && items.compactMap({ $0.string(forType: entryType) }).compactMap(UUID.init(uuidString:)) == generation.entries.map(\.id)
            && items.compactMap({ $0.string(forType: .fileURL) }) == generation.entries.map(\.representation)
    }

    private static func entries(_ generation: Generation, ids: [UUID]) -> [Entry]? {
        let lookup = Dictionary(uniqueKeysWithValues: generation.entries.map { ($0.id, $0) })
        let selected = ids.compactMap { lookup[$0] }
        return selected.count == ids.count ? selected : nil
    }

    private static func identity(of pasteboard: NSPasteboard) -> String {
        pasteboard.name.rawValue
    }

    static func isFileURLClipboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return false }
        return items.allSatisfy { $0.types.contains(.fileURL) }
    }

    /// Only the parent is resolved: a link on the clipboard is the item itself, never its target.
    private static func clipboardPath(_ url: URL) -> String {
        let physical = FileDropPlanner.physicalSystemAliasURL(url).standardizedFileURL
        return physical.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(physical.lastPathComponent, isDirectory: false).path
    }

    /// Each item with the real path of its folder and its own identity. A link is not followed.
    private static func transferableItems(_ urls: [URL]) throws -> ([URL], [FileObjectIdentity]) {
        var items: [URL] = []
        var identities: [FileObjectIdentity] = []
        for url in urls {
            let name = url.lastPathComponent
            guard let item = FileDropPlanner.realParentURL(url),
                  let identity = try? FileObjectIdentity.capture(at: item) else {
                throw FileClipboardError.refused(.unavailable(name))
            }
            guard FileDropPlanner.transferableKinds.contains(identity.kind), identity.device != 0 else {
                throw FileClipboardError.refused(.unsupportedKind(name))
            }
            items.append(item)
            identities.append(identity)
        }
        return (items, identities)
    }
}
