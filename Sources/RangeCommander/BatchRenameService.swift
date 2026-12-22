import Foundation

struct BatchRenameOptions: Equatable, Sendable {
    enum Placement: String, CaseIterable, Sendable {
        case off
        case beforeName
        case afterName
    }

    enum NameCase: String, CaseIterable, Sendable {
        case unchanged
        case lowercase
        case uppercase
        case capitalized
    }

    enum ExtensionCase: String, CaseIterable, Sendable {
        case unchanged
        case lowercase
    }

    var prefix = ""
    var suffix = ""
    var counterPlacement = Placement.off
    var counterStart = 1
    var counterStep = 1
    var counterDigits = 1
    var nameCase = NameCase.unchanged
    var extensionCase = ExtensionCase.unchanged
    var datePlacement = Placement.off
}

struct RenamePlanItem: Identifiable, Hashable {
    enum Status: String, Hashable {
        case ready
        case unchanged
        case conflict
        case invalid

        // Status identity stays language-independent; only its presentation is localized.
        var localizedTitle: String { L10n.string("rename.status.\(rawValue)") }
    }

    let original: URL
    let candidate: URL
    let status: Status

    var id: String { original.path }
    var isExecutable: Bool { status == .ready }
}

/// What the Undo of a finished rename needs. Undo only gives the names back, so it requires the
/// renamed item and its folder to be the same objects; it never lists what is below the item.
struct RenameReceipt: @unchecked Sendable {
    fileprivate struct Entry {
        let url: URL
        let folder: URL
        let move: RenameMove
        let identity: FileObjectIdentity
        let folderIdentity: FileObjectIdentity
    }

    fileprivate let entries: [Entry]
    var count: Int { entries.count }
}

/// Previews and renames do file system calls, so the sheets call them off the main actor. Only
/// `record` and the synchronous `apply` use the main actor, because the history lives there.
final class BatchRenameService: @unchecked Sendable {
    /// See `FileOperationCalls.renameExclusively`.
    typealias RenameExclusively = @Sendable (Int32, String, Int32, String) -> Int32

    private let history: OperationHistory
    private let renameExclusively: RenameExclusively
    /// A test hook that runs after every item has its new name. Its root must be the renamed item.
    private let captureSnapshot: ((URL) throws -> FileTreeSnapshot)?

    init(
        history: OperationHistory,
        renameExclusively: @escaping RenameExclusively = FileOperationCalls().renameExclusively,
        captureSnapshot: ((URL) throws -> FileTreeSnapshot)? = nil
    ) {
        self.history = history
        self.renameExclusively = renameExclusively
        self.captureSnapshot = captureSnapshot
    }

    func preview(sources: [URL], pattern: String, replacement: String) throws -> [RenamePlanItem] {
        let expression: NSRegularExpression
        do {
            expression = try NSRegularExpression(pattern: pattern)
        } catch {
            throw NSError(domain: "RangeCommander.Rename", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L10n.string("rename.error.regex", error.localizedDescription)
            ])
        }

        let proposals: [(original: URL, newName: String?)] = sources.map { source in
            let original = source.standardizedFileURL
            let oldName = original.lastPathComponent
            let range = NSRange(oldName.startIndex..<oldName.endIndex, in: oldName)
            let newName = expression.stringByReplacingMatches(
                in: oldName,
                range: range,
                withTemplate: replacement
            )
            return (original, newName)
        }
        return plan(from: proposals)
    }

    func previewAffixes(sources: [URL], prefix: String, suffix: String) throws -> [RenamePlanItem] {
        let replacement = NSRegularExpression.escapedTemplate(for: prefix) + "$1"
            + NSRegularExpression.escapedTemplate(for: suffix) + "$2"
        return try preview(sources: sources, pattern: "^(.*?)(\\.[^.]+)?$", replacement: replacement)
    }

    func previewSimple(
        sources: [URL],
        options: BatchRenameOptions,
        locale: Locale,
        timeZone: TimeZone
    ) throws -> [RenamePlanItem] {
        let dateFormatter: DateFormatter? = options.datePlacement == .off ? nil : {
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter
        }()

        let proposals: [(original: URL, newName: String?)] = sources.enumerated().map { index, source in
            let original = source.standardizedFileURL
            let (stem, ext) = Self.splitName(original.lastPathComponent)

            let transformedStem: String = switch options.nameCase {
            case .unchanged: stem
            case .lowercase: stem.lowercased(with: locale)
            case .uppercase: stem.uppercased(with: locale)
            case .capitalized: stem.capitalized(with: locale)
            }
            let transformedExt: String = switch options.extensionCase {
            case .unchanged: ext
            case .lowercase: ext.lowercased(with: locale)
            }
            let core = options.prefix + transformedStem + options.suffix

            let counterText: String
            if options.counterPlacement == .off {
                counterText = ""
            } else if let formatted = Self.formatCounter(
                index: index,
                start: options.counterStart,
                step: options.counterStep,
                digits: options.counterDigits
            ) {
                counterText = formatted
            } else {
                return (original, nil)
            }

            let dateText: String
            if let dateFormatter {
                guard let modifiedDate = Self.modificationDate(of: original) else {
                    return (original, nil)
                }
                dateText = dateFormatter.string(from: modifiedDate)
            } else {
                dateText = ""
            }

            let parts = [
                options.counterPlacement == .beforeName ? counterText : "",
                options.datePlacement == .beforeName ? dateText : "",
                core,
                options.datePlacement == .afterName ? dateText : "",
                options.counterPlacement == .afterName ? counterText : ""
            ].filter { !$0.isEmpty }
            return (original, parts.joined(separator: " ") + transformedExt)
        }
        return plan(from: proposals)
    }

    private func plan(from proposals: [(original: URL, newName: String?)]) -> [RenamePlanItem] {
        let valid: [(original: URL, candidate: URL)?] = proposals.map { original, newName in
            guard let newName,
                  !newName.isEmpty,
                  newName != ".",
                  newName != "..",
                  !newName.contains("/"),
                  !newName.contains("\0") else {
                return nil
            }
            let candidate = original.deletingLastPathComponent()
                .appendingPathComponent(newName)
                .standardizedFileURL
            return (original, candidate)
        }
        let prepared = valid.compactMap { $0 }
        let candidates = Dictionary(grouping: prepared, by: \.candidate.path)
        let steps = RenamePlanner().steps(for: prepared.map { RenameMove($0.original, to: $0.candidate) })
        var preparedIndex = 0
        return zip(proposals, valid).map { proposal, item in
            guard let item else {
                return RenamePlanItem(original: proposal.original, candidate: proposal.original, status: .invalid)
            }
            let step = steps[preparedIndex]
            preparedIndex += 1
            let duplicateInPlan = (candidates[item.candidate.path]?.count ?? 0) > 1
            return RenamePlanItem(
                original: item.original,
                candidate: item.candidate,
                status: duplicateInPlan ? .conflict : step.status
            )
        }
    }

    /// Splits a file name the same way as `^(.*?)(\.[^.]+)?$` in affix mode.
    private static func splitName(_ name: String) -> (stem: String, ext: String) {
        if let dot = name.lastIndex(of: "."), name.index(after: dot) < name.endIndex {
            return (String(name[..<dot]), String(name[dot...]))
        }
        return (name, "")
    }

    private static func formatCounter(index: Int, start: Int, step: Int, digits: Int) -> String? {
        let (offset, overflow1) = index.multipliedReportingOverflow(by: step)
        let (value, overflow2) = start.addingReportingOverflow(offset)
        guard !overflow1, !overflow2 else { return nil }
        let negative = value < 0
        let magnitude = String(value.magnitude)
        let width = max(0, digits)
        let padding = width > magnitude.count ? String(repeating: "0", count: width - magnitude.count) : ""
        return (negative ? "-" : "") + padding + magnitude
    }

    /// Reads the item's own modification time without following symbolic links.
    private static func modificationDate(of url: URL) -> Date? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) } ?? -1
        }
        guard status == 0 else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }

    func previewSingle(source: URL, newName: String) -> RenamePlanItem {
        let original = source.standardizedFileURL
        guard !newName.isEmpty,
              newName != ".",
              newName != "..",
              !newName.contains("/"),
              !newName.contains("\\"),
              !newName.contains("\0") else {
            return RenamePlanItem(original: original, candidate: original, status: .invalid)
        }

        let candidate = original.deletingLastPathComponent()
            .appendingPathComponent(newName)
            .standardizedFileURL
        let step = RenamePlanner().steps(for: [RenameMove(original, to: candidate)])[0]
        return RenamePlanItem(original: original, candidate: candidate, status: step.status)
    }

    /// Renames and records the Undo on the main actor. The app uses `rename` and `record` instead.
    @MainActor
    @discardableResult
    func apply(_ plan: [RenamePlanItem]) throws -> Int {
        let receipt = try rename(plan)
        record(receipt)
        return receipt.count
    }

    /// Renames off the main actor. A cancelled task is refused just before the first change on
    /// disk; after that the rename finishes or is rolled back.
    func rename(_ plan: [RenamePlanItem]) throws -> RenameReceipt {
        guard !plan.contains(where: { $0.status == .conflict || $0.status == .invalid }) else {
            throw NSError(domain: "RangeCommander.Rename", code: 3, userInfo: [
                NSLocalizedDescriptionKey: L10n.string("rename.error.invalidPlan")
            ])
        }
        let executable = plan.filter(\.isExecutable)
        guard !executable.isEmpty else {
            throw NSError(domain: "RangeCommander.Rename", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L10n.string("rename.error.emptyPlan")
            ])
        }
        let uniqueCandidates = Set(plan.map(\.candidate.path))
        guard uniqueCandidates.count == plan.count, executable.allSatisfy({ staysInFolder($0) }) else {
            throw NSError(domain: "RangeCommander.Rename", code: 3, userInfo: [
                NSLocalizedDescriptionKey: L10n.string("rename.error.invalidPlan")
            ])
        }
        let items = try RenamePlanner().items(for: executable.map { RenameMove($0.original, to: $0.candidate) })
        guard !items.isEmpty else {
            throw NSError(domain: "RangeCommander.Rename", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L10n.string("rename.error.emptyPlan")
            ])
        }
        try Task.checkCancellation()
        // Do not publish a rename without a complete safety receipt for undo.
        let entries = try RenameItem.rename(items, renameExclusively) { [captureSnapshot] renamed in
            var folders: [String: FileObjectIdentity] = [:]
            return try renamed.map { item in
                let url = item.url(.new)
                if let captureSnapshot, try captureSnapshot(url).rootIdentity != item.identity {
                    throw FileManagerError.itemChangedSinceOperation(url)
                }
                let folder = URL(fileURLWithPath: item.move.folder, isDirectory: true)
                let folderIdentity = try folders[item.move.folder] ?? FileObjectIdentity.capture(at: folder)
                folders[item.move.folder] = folderIdentity
                return RenameReceipt.Entry(
                    url: url, folder: folder,
                    move: RenameMove(folder: item.move.folder, name: item.move.newName, newName: item.move.name),
                    identity: item.identity, folderIdentity: folderIdentity)
            }
        }
        return RenameReceipt(entries: entries)
    }

    /// After an error, AppModel keeps the Undo record only if the action reported no progress.
    @MainActor
    func record(_ receipt: RenameReceipt) {
        let entries = receipt.entries
        history.record(L10n.string("undo.renameItems", entries.count), paths: entries.map(\.url),
                       total: 1) { [renameExclusively] _ in
            try Task.checkCancellation()
            let undone = try RenamePlanner().items(for: entries.reversed().map(\.move))
            for entry in entries.reversed() {
                guard entry.folderIdentity.matches(at: entry.folder) else {
                    throw FileManagerError.itemChangedSinceOperation(entry.folder)
                }
                guard entry.identity.matches(at: entry.url) else {
                    throw FileManagerError.itemChangedSinceOperation(entry.url)
                }
            }
            try RenameItem.rename(undone, renameExclusively) { _ in }
        }
    }

    /// One folder can have more paths, for example below `/var` and `/private/var`.
    private func staysInFolder(_ item: RenamePlanItem) -> Bool {
        let folders = [item.original, item.candidate].map { $0.deletingLastPathComponent() }
        return folders[0].path == folders[1].path
            || (try? FileObjectIdentity.capture(at: folders[0])) == (try? FileObjectIdentity.capture(at: folders[1]))
    }
}

/// A change of one name in a folder. Swift compares NFC and NFD as equal, but both names keep
/// their exact bytes.
private struct RenameMove {
    let folder: String
    let name: String
    let newName: String

    init(folder: String, name: String, newName: String) {
        self.folder = folder
        self.name = name
        self.newName = newName
    }

    init(_ original: URL, to candidate: URL) {
        self.init(folder: original.deletingLastPathComponent().path, name: FileExchange.name(ofPath: original.path),
                  newName: FileExchange.name(ofPath: FileExchange.fileSystemPath(candidate)))
    }

    func path(_ name: String) -> String { folder.hasSuffix("/") ? folder + name : folder + "/" + name }
    /// `URL(fileURLWithPath:)` would change the name to NFD.
    func url(_ name: String) -> URL {
        path(name).withCString { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil) }
    }
}

/// Decides how items can get their new names. The preview, the rename and its Undo all use it.
/// A volume can find an item by another letter case, Unicode form or short name, and hard links
/// have one identity, so only a listing shows which entry a name leads to.
private final class RenamePlanner {
    enum Step: Equatable {
        /// Only `direct` changes the spelling of the item's own name.
        case unchanged, direct, conflict
        /// The index of the item that must move first, excluding unchanged entries.
        case move(blockedBy: Int?)

        var status: RenamePlanItem.Status {
            switch self {
            case .unchanged: .unchanged
            case .direct, .move: .ready
            case .conflict: .conflict
            }
        }
    }

    private struct Folder: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Entry: Hashable {
        let folder: Folder
        let name: [UInt8]
    }

    /// The exact names in each folder that was needed, by their folded name.
    private var listings: [Folder: [String: [String]]] = [:]

    func steps(for moves: [RenameMove]) -> [Step] {
        var taken: [Int: Entry] = [:]
        var steps = moves.enumerated().map { index, move -> Step in
            if move.name == move.newName { return .unchanged }
            switch PathOccupancy.check(move.url(move.newName)) {
            case .free: return .move(blockedBy: nil)
            case .unknown: return .conflict
            case .occupied: break
            }
            guard let own = entry(move.name, move), let target = entry(move.newName, move) else { return .conflict }
            guard own == target else {
                taken[index] = target
                return .move(blockedBy: nil)
            }
            return String(decoding: own.name, as: UTF8.self) == move.newName ? .unchanged : .direct
        }
        if !taken.isEmpty {
            var freed: [Entry: Int] = [:]
            var itemIndex = 0
            for (move, step) in zip(moves, steps) where step != .unchanged {
                if case .move = step, let source = entry(move.name, move) { freed[source] = itemIndex }
                itemIndex += 1
            }
            for (index, target) in taken {
                if let blocker = freed[target] { steps[index] = .move(blockedBy: blocker) }
                else { steps[index] = .conflict }
            }
        }
        return steps
    }

    /// The items that need a new name, with the exact names that they have now.
    func items(for moves: [RenameMove]) throws -> [RenameItem] {
        var entries: Set<Entry> = []
        return try zip(moves, steps(for: moves)).compactMap { move, step in
            let source = move.url(move.name)
            guard PathOccupancy.check(source) == .occupied else { throw FileManagerError.sourceMissing(source) }
            let blocker: Int?
            switch step {
            case .unchanged: return nil
            case .conflict: throw FileManagerError.destinationExists(move.url(move.newName))
            case .direct: blocker = nil
            case .move(let index): blocker = index
            }
            guard let entry = entry(move.name, move), entries.insert(entry).inserted else {
                throw FileManagerError.itemChangedSinceOperation(source)
            }
            let exact = RenameMove(folder: move.folder, name: String(decoding: entry.name, as: UTF8.self), newName: move.newName)
            return RenameItem(move: exact, isDirect: step == .direct, blocker: blocker,
                              identity: try FileObjectIdentity.capture(at: source))
        }
    }

    /// Nil if the folder cannot be listed, or if not exactly one of its entries is possible.
    private func entry(_ name: String, _ move: RenameMove) -> Entry? {
        var info = stat()
        guard stat(move.folder, &info) == 0 else { return nil }
        let folder = Folder(device: info.st_dev, inode: info.st_ino)
        if listings[folder] == nil { listings[folder] = Dictionary(grouping: Self.names(in: move.folder), by: Self.folded) }
        let similar = listings[folder]?[Self.folded(name)] ?? []
        if let exact = similar.first(where: { $0.utf8.elementsEqual(name.utf8) }) {
            return Entry(folder: folder, name: Array(exact.utf8))
        }
        guard let identity = try? FileObjectIdentity.capture(at: move.url(name)) else { return nil }
        let found = similar.filter { identity.matches(at: move.url($0)) }
        return found.count == 1 ? Entry(folder: folder, name: Array(found[0].utf8)) : nil
    }

    private static func folded(_ name: String) -> String { name.folding(options: .caseInsensitive, locale: nil) }

    /// Every exact name. Empty if the folder cannot be read to its end.
    static func names(in folder: String) -> [String] {
        guard let stream = opendir(folder) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            names.append(withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            })
            errno = 0
        }
        return errno == 0 ? names : []
    }
}

/// An item during a rename, its rollback or its Undo.
private struct RenameItem {
    enum Place { case old, temporary, new }

    let move: RenameMove
    let isDirect: Bool
    let blocker: Int?
    private var temporaryName = ""
    private(set) var identity: FileObjectIdentity
    private(set) var place = Place.old
    /// Where the item can be when that is not certain, or where an item of another app was moved
    /// by mistake. It is not moved again.
    private var lostPlaces: [Place] = []

    init(move: RenameMove, isDirect: Bool, blocker: Int?, identity: FileObjectIdentity) {
        self.move = move
        self.isDirect = isDirect
        self.blocker = blocker
        self.identity = identity
    }

    private struct Step {
        let index: Int
        let from: Place
        let to: Place
    }

    /// Follow occupied names to the free end, then unwind. A loop needs one name set aside.
    private static func schedule(_ items: [RenameItem]) -> [Step] {
        enum Visit { case unseen, visiting, done }
        var visits = Array(repeating: Visit.unseen, count: items.count)
        var steps: [Step] = []
        for start in items.indices where visits[start] == .unseen {
            var path: [Int] = []
            var next: Int? = start
            while let index = next, visits[index] == .unseen {
                visits[index] = .visiting
                path.append(index)
                next = items[index].blocker
            }
            if let index = next, visits[index] == .visiting {
                steps.append(Step(index: index, from: .old, to: .temporary))
            }
            for index in path.reversed() {
                steps.append(Step(index: index, from: index == next ? .temporary : .old, to: .new))
                visits[index] = .done
            }
        }
        return steps
    }

    /// Keep receipt order independent of execution order. Journal even a failed attempt because
    /// the volume may have moved the item. Undo attempts in reverse order if any step or finish fails.
    static func rename<Output>(_ items: [RenameItem], _ renameExclusively: BatchRenameService.RenameExclusively,
                               finish: ([RenameItem]) throws -> Output) throws -> Output {
        var items = items
        let steps = schedule(items)
        var attempted = 0
        do {
            for step in steps {
                attempted += 1
                try items[step.index].move(to: step.to, renameExclusively)
            }
            return try finish(items)
        } catch {
            for step in steps.prefix(attempted).reversed() {
                let index = step.index
                if items[index].place != step.from && items[index].canTake(step.from) {
                    try? items[index].move(to: step.from, renameExclusively)
                }
                // Its old name is in use. Set it aside if another item needs its new name to return.
                if step.from == .old, items[index].place == .new,
                   let blocker = items[index].blocker, items[blocker].place != .old {
                    try? items[index].move(to: .temporary, renameExclusively)
                }
            }
            // A new name is easier to find than a temporary one.
            for index in items.indices where items[index].place == .temporary && items[index].canTake(.new) {
                try? items[index].move(to: .new, renameExclusively)
            }
            let paths = items.flatMap(\.unreturnedPaths)
            if paths.isEmpty { throw error }
            let failure = FileManagerError.rollbackFailed(paths[0])
            if paths.count == 1 { throw failure }
            throw LocalCopyExecutionFailure(failure, disposition: .rollbackFailed, affectedPaths: paths)
        }
    }

    func url(_ place: Place) -> URL { move.url(name(place)) }

    private var unreturnedPaths: [URL] {
        lostPlaces.isEmpty ? (place == .old ? [] : [url(place)]) : lostPlaces.map(url)
    }

    private func name(_ place: Place) -> String {
        switch place {
        case .old: move.name
        case .temporary: temporaryName
        case .new: move.newName
        }
    }

    /// Both names lead to the same entry.
    private func isOwnName(_ destination: Place) -> Bool {
        isDirect && place != .temporary && destination != .temporary
    }

    private func canTake(_ destination: Place) -> Bool {
        isOwnName(destination) ? identity.matches(at: url(destination)) : PathOccupancy.check(url(destination)) == .free
    }

    /// Reserve two bytes for an AppleDouble companion, and allow for HFS+ decomposition.
    private func makeTemporaryName() -> String {
        let prefix = ".mfm-rename-\(UUID().uuidString)"
        let limit = pathconf(move.folder, _PC_NAME_MAX)
        func bytes(_ text: String) -> Int {
            max(text.utf8.count, text.decomposedStringWithCanonicalMapping.utf8.count)
        }
        let available = min(limit > 0 ? limit : 255, 255, Int(PATH_MAX) - 1 - bytes(move.path(""))) - 2
        var remaining = available - prefix.utf8.count - 1
        var suffix = ""
        for character in move.name {
            remaining -= bytes(String(character))
            if remaining < 0 { break }
            suffix.append(character)
        }
        return suffix.isEmpty ? prefix : prefix + "-" + suffix
    }

    private mutating func move(to destination: Place, _ renameExclusively: BatchRenameService.RenameExclusively) throws {
        if destination == .temporary && temporaryName.isEmpty { temporaryName = makeTemporaryName() }
        let source = url(place), target = url(destination)
        guard lostPlaces.isEmpty, identity.matches(at: source) else {
            throw PathOccupancy.check(source) == .free ? FileManagerError.sourceMissing(source)
                : FileManagerError.itemChangedSinceOperation(source)
        }
        let sourcePath = move.path(name(place)), targetPath = move.path(name(destination))
        // Open only for one rename, so that a large plan cannot use up all descriptors.
        let emptyFile = FileExchange.EmptyFile(at: source, identity: identity)
        var code = renameExclusively(AT_FDCWD, sourcePath, AT_FDCWD, targetPath)
        if code == ENOTSUP {
            // For example exFAT and FAT. This error does not prove that the name is free. An own
            // attribute file "._name" moves together with its item.
            if !isOwnName(destination) {
                let folder = try FileExchange.Directory(URL(fileURLWithPath: move.folder, isDirectory: true), expected: nil)
                try FileExchange.requireNoOrdinaryAttributeFile(for: name(destination), in: folder.descriptor, at: target)
            }
            guard identity.matches(at: source) else { throw FileManagerError.itemChangedSinceOperation(source) }
            // Keep this check last. Only an item that appears between it and the rename could be replaced.
            guard canTake(destination) else { throw FileManagerError.destinationExists(target) }
            code = Darwin.rename(sourcePath, targetPath) == 0 ? 0 : errno
        } else if code == EEXIST, isOwnName(destination), identity.matches(at: source), identity.matches(at: target) {
            // Some volumes may refuse a different spelling of the item's own name.
            try move(to: .temporary, renameExclusively)
            return try move(to: destination, renameExclusively)
        }

        // The rename can return an error after it moved the item.
        var places = code == 0 ? [destination, place] : [place, destination]
        if code != 0, isOwnName(destination) {
            // Both spellings lead to the item. Only a listing shows which one it has.
            let hasOldName = RenamePlanner.names(in: move.folder).contains { $0.utf8.elementsEqual(move.name.utf8) }
            places = hasOldName ? [.old, .new] : [.new, .old]
        }
        let found = places.compactMap { place in
            (identity.matches(at: url(place)) ? identity : emptyFile?.newIdentity(at: url(place))).map { (place, $0) }
        }.first
        if let found {
            (place, identity) = found
        } else {
            lostPlaces = code == 0 && PathOccupancy.check(target) == .occupied ? [destination] : places
        }
        guard code == 0 else {
            // Not the source, which can have a temporary name.
            throw code == EEXIST ? FileManagerError.destinationExists(target) : FileManagerError.moveFailed(url(.old), code)
        }
        guard found != nil, place == destination else { throw FileManagerError.itemChangedSinceOperation(target) }
    }
}
