import Darwin
import Foundation

/// Every item of a source that moves to another volume, or of its copy, as it was when it was
/// listed. Only such a list allows removing anything. It reads open folders and never follows a
/// link. It compares the bytes of names, because strings are also equal in another Unicode form.
///
/// It compares no contents, and a write through a memory map may not change any of these values.
final class VerifiedTree {
    /// The system controls these two attributes, so a copy may have none or other ones.
    static let systemAttributes = Set(["com.apple.macl", "com.apple.provenance"].map { Array($0.utf8) })
    fileprivate static let finderInfoName = Array("com.apple.FinderInfo".utf8)

    struct Volume {
        let type: String
        /// Without its own attributes, a volume keeps those of "name" in a file "._name".
        let storage: FileQuarantine.Storage
        var isReadOnly = false

        var isFAT: Bool { type == "exfat" || type == "msdos" }
        /// Such a volume keeps permissions, access lists and flags.
        var keepsMetadata: Bool { type == "apfs" || type == "hfs" }
        /// On other volumes, such as network ones, nobody measured which values stay the same.
        var isMeasured: Bool { isFAT || keepsMetadata }
    }

    struct State: Equatable {
        struct Time: Equatable {
            var seconds: Int, nanoseconds: Int
            init(_ time: timespec) { (seconds, nanoseconds) = (time.tv_sec, time.tv_nsec) }
        }

        var identity: FileObjectIdentity
        var mode: mode_t, links: nlink_t, owner: uid_t, group: gid_t, flags: UInt32
        var size: Int64, modified: Time, changed: Time

        init(_ info: stat) {
            identity = FileObjectIdentity(info)
            (mode, links, owner, group, flags) = (info.st_mode, info.st_nlink, info.st_uid, info.st_gid, info.st_flags)
            (size, modified, changed) = (Int64(info.st_size), Time(info.st_mtimespec), Time(info.st_ctimespec))
        }

        /// exFAT and FAT do not keep the inode of an empty file.
        fileprivate func isSameItem(as found: Self, on volume: Volume) -> Bool {
            let ignoresInode = volume.isFAT && identity.kind == mode_t(S_IFREG) && size == 0 && found.size == 0
            return found.identity == (ignoresInode ? identity.withInode(of: found.identity) : identity)
        }

        /// `hasRemovedLink`: this operation removed another name of the file. `isEmptied`: it removed
        /// what the folder contained. `isMoved`: it renamed or exchanged the item.
        func matches(_ found: Self, on volume: Volume, hasRemovedLink: Bool = false,
                     isEmptied: Bool = false, isMoved: Bool = false) -> Bool {
            guard isSameItem(as: found, on: volume) else { return false }
            guard volume.isMeasured else {
                return identity.kind != mode_t(S_IFREG) || (size == found.size && modified == found.modified)
            }
            let isFolder = identity.kind == mode_t(S_IFDIR)
            var expected = self
            expected.identity = found.identity
            if isFolder, isEmptied { (expected.size, expected.modified) = (found.size, found.modified) }
            if isFolder ? isEmptied : hasRemovedLink { (expected.links, expected.changed) = (found.links, found.changed) }
            if isMoved { expected.changed = found.changed }
            return expected == found
        }
    }

    struct Details: Equatable {
        /// The target of a link, without the final zero.
        var link: [CChar]?
        var attributes: [[UInt8]: Int] = [:]
        var quarantine: Data?
        var finderInfo: Data?
        /// An entry has three parts: the UUID, the kind with its flags, and the rights. Its names depend
        /// on a lookup that can fail. Any other line is complete, as its only part.
        var accessList: [[String]] = []
        /// Of a compressed file: the sizes of the two attributes with its data, or -1 without a fork.
        /// The size of such a file is only a number in the first one.
        var compression: [Int]?
    }

    final class Item {
        /// Its exact name in its folder. Compare only the bytes.
        let name: String
        let state: State
        let details: Details
        let children: [Item]
        var kind: mode_t { state.identity.kind }

        fileprivate init(name: String, state: State, details: Details, children: [Item]) {
            (self.name, self.state, self.details, self.children) = (name, state, details, children)
        }
    }

    let parent: FileExchange.Directory
    let volume: Volume
    let name: String
    let path: String
    let root: Item
    private let isMoved: Bool
    /// By the bytes of the path below the root. They start with "/", and the root has none.
    private let items: [[UInt8]: Item]

    /// With `names`, it lists exactly these items of a copy or an older list, and anything else is an
    /// error: a volume can list a name in another form than the one that created the item.
    /// `requiresRemoval` refuses items that cannot be removed.
    init(_ name: String, in parent: FileExchange.Directory, on volume: Volume, like names: VerifiedTree? = nil,
         requiresRemoval: Bool = false, onEntry: (() throws -> Void)? = nil,
         check: ((_ path: String, _ info: stat) throws -> Void)? = nil) throws {
        let folder = parent.url.path
        path = URL(exactPath: (folder == "/" ? "" : folder) + "/" + name).path
        (self.name, self.parent, self.volume, isMoved) = (name, parent, volume, false)
        if requiresRemoval, volume.isReadOnly { throw FileManagerError.moveFailed(URL(exactPath: path), EROFS) }
        if volume.storage != .supported, Self.isReserved(name) {
            throw FileManagerError.unsupportedItem(URL(exactPath: path))
        }
        try parent.requireCurrent()
        var listing = Listing(volume: volume, device: try parent.identity().device, rootLength: path.utf8.count,
                              requiresRemoval: requiresRemoval, onEntry: onEntry, check: check)
        root = try listing.add(name, in: parent.descriptor, at: path, like: names?.root)
        items = listing.items
    }

    private init(_ tree: VerifiedTree, movedTo name: String, in parent: FileExchange.Directory) {
        let folder = parent.url.path
        path = URL(exactPath: (folder == "/" ? "" : folder) + "/" + name).path
        (self.name, self.parent, volume, isMoved) = (name, parent, tree.volume, true)
        (root, items) = (tree.root, tree.items)
    }

    /// The same list after this operation renamed or exchanged the root on its volume.
    func moved(to name: String, in parent: FileExchange.Directory) -> VerifiedTree {
        VerifiedTree(self, movedTo: name, in: parent)
    }

    var url: URL { URL(exactPath: path) }

    /// The size of all files, each name separately. A sum that is too large stays the largest number.
    var size: Int64 {
        items.values.reduce(0) { sum, item in
            guard item.kind == mode_t(S_IFREG) else { return sum }
            let (total, overflow) = sum.addingReportingOverflow(item.state.size)
            return overflow ? .max : total
        }
    }

    /// Finds an item by the exact bytes of its whole path.
    func item(at path: String) -> Item? {
        path.utf8.starts(with: self.path.utf8) ? items[Array(path.utf8.dropFirst(self.path.utf8.count))] : nil
    }

    // MARK: Checks

    /// An open source must be exactly the listed item.
    func requireUnchanged(_ descriptor: Int32, at path: String) throws {
        let changed = FileManagerError.copySourceChanged(URL(exactPath: path))
        guard let item = item(at: path) else { throw changed }
        do { try requireUnchanged(item, descriptor, at: path, removedLinks: []) }
        catch FileManagerError.itemChangedSinceOperation { throw changed }
    }

    /// Lists everything again. `removedLinks` are files of which this operation removed another name.
    /// Use `onEntry` only to cancel, so never in a rollback or after the last point of cancellation.
    func requireUnchanged(requiresRemoval: Bool = false, removedLinks: Set<FileObjectIdentity> = [],
                          onEntry: (() throws -> Void)? = nil) throws {
        let current = try VerifiedTree(name, in: parent, on: volume, like: self,
                                       requiresRemoval: requiresRemoval, onEntry: onEntry)
        try compare(with: current) { item, found, path in
            guard isUnchanged(item, found.state, removedLinks), item.details == found.details else {
                throw FileManagerError.itemChangedSinceOperation(URL(exactPath: self.path + path))
            }
        }
    }

    /// Verifies that every listed item still exists at its exact name with the same identity.
    /// Its contents or times may be newer. Used only before strictly removing a copy in a rollback.
    func requireAllIdentitiesPresent() throws {
        try parent.requireCurrent()
        func check(_ item: Item, in folder: Int32, at path: String) throws {
            var info = stat()
            let url = URL(exactPath: path)
            guard fstatat(folder, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.readFailure(path) }
            guard item.state.isSameItem(as: State(info), on: volume) else {
                throw FileManagerError.itemChangedSinceOperation(url)
            }
            guard item.kind == mode_t(S_IFDIR) else { return }
            let opened = try Self.open(item.name, item.kind, in: folder, at: path)
            defer { withExtendedLifetime(opened) {} }
            var openedInfo = stat()
            guard fstat(opened.descriptor, &openedInfo) == 0 else { throw Self.readFailure(path) }
            guard item.state.isSameItem(as: State(openedInfo), on: volume) else {
                throw FileManagerError.itemChangedSinceOperation(url)
            }
            for child in item.children {
                try check(child, in: opened.descriptor, at: path + "/" + child.name)
            }
        }
        try check(root, in: parent.descriptor, at: path)
    }

    /// Requires everything that a copy of this source has to keep. The copy was listed with the
    /// names of the source. Only APFS and HFS+ keep the rest, and only a measured source is sure
    /// to report it correctly.
    func requireComplete(_ copy: VerifiedTree) throws {
        let comparesMetadata = volume.isMeasured && copy.volume.keepsMetadata
        func attributes(_ item: Item) -> [[UInt8]: Int] {
            item.details.attributes.filter { !Self.systemAttributes.contains($0.key) && $0.key != Self.finderInfoName }
        }
        // The target folder decides about the inherited entries.
        func ownAccessList(_ item: Item) -> [[String]] { item.details.accessList.filter { !Self.isInherited($0) } }
        func metadata(_ item: Item) -> [UInt32] {
            [UInt32(item.state.mode & 0o777), item.state.flags & UInt32(UF_HIDDEN | UF_NODUMP)]
        }
        try compare(with: copy) { item, copied, path in
            guard item.kind == copied.kind, item.details.link == copied.details.link,
                  item.kind != mode_t(S_IFREG) || item.state.size == copied.state.size else {
                throw FileManagerError.itemChangedSinceOperation(URL(exactPath: copy.path + path))
            }
            guard item.details.quarantine == copied.details.quarantine else {
                throw FileQuarantineError.different(path: copy.path + path)
            }
            guard attributes(item) == attributes(copied),
                  Self.keepsFinderInfo((item.details.finderInfo, item.state.flags),
                                       in: (copied.details.finderInfo, copied.state.flags)),
                  copied.details.compression == nil || copied.details.compression == item.details.compression,
                  !comparesMetadata
                    || (metadata(item) == metadata(copied) && ownAccessList(item) == ownAccessList(copied)
                        && abs(item.state.modified.seconds - copied.state.modified.seconds) <= 2) else {
                throw FileManagerError.copyFailed(URL(exactPath: self.path + path), ENOTSUP)
            }
        }
    }

    /// Volumes keep the same "invisible" as UF_HIDDEN, as a bit of the Finder info, or as both.
    /// Everything else in the Finder info must be the same.
    static func keepsFinderInfo(_ source: (info: Data?, flags: UInt32), in copy: (info: Data?, flags: UInt32)) -> Bool {
        func split(_ info: Data?) -> (isInvisible: Bool, rest: Data?) {
            guard let info, info.count == 32 else { return (false, info) }
            var bytes = [UInt8](info)
            let isInvisible = bytes[8] & 0x40 != 0
            bytes[8] &= ~0x40
            return (isInvisible, bytes.contains { $0 != 0 } ? Data(bytes) : nil)
        }
        let original = split(source.info), copied = split(copy.info)
        return original.rest == copied.rest
            && (!original.isInvisible || copied.isInvisible || copy.flags & UInt32(UF_HIDDEN) != 0)
            && (!copied.isInvisible || original.isInvisible || source.flags & UInt32(UF_HIDDEN) != 0)
    }

    /// The parts of the text of an access list. Empty fields count, so that no field can move.
    static func accessEntries(_ text: String) -> [[String]] {
        func split(_ text: String, _ separator: Unicode.Scalar) -> [String] {
            text.unicodeScalars.split(separator: separator, omittingEmptySubsequences: false).map { String($0) }
        }
        var lines = split(text, "\n")
        if lines.last == "" { lines.removeLast() }
        // Another first line has flags of the list itself.
        if lines.first == "!#acl 1" { lines.removeFirst() }
        return lines.map { line in
            let fields = split(line, ":")
            return fields.count >= 5 ? [fields[1], fields[fields.count - 2], fields[fields.count - 1]] : [line]
        }
    }

    static func isInherited(_ entry: [String]) -> Bool {
        entry.count == 3 && entry[1].split(separator: ",", omittingEmptySubsequences: false).contains("inherited")
    }

    /// Both lists have the same names. Items come before their folder, which they can change.
    private func compare(with other: VerifiedTree, _ check: (Item, Item, _ path: String) throws -> Void) throws {
        func compare(_ item: Item, _ found: Item, _ path: String) throws {
            // `zip` would leave out the rest.
            guard item.children.count == found.children.count else {
                throw FileManagerError.itemChangedSinceOperation(URL(exactPath: other.path + path))
            }
            for (child, foundChild) in zip(item.children, found.children) {
                try compare(child, foundChild, path + "/" + child.name)
            }
            try check(item, found, path)
        }
        try compare(root, other.root, "")
    }

    private func isUnchanged(_ item: Item, _ found: State, _ removedLinks: Set<FileObjectIdentity>,
                             isEmptied: Bool = false) -> Bool {
        item.state.matches(found, on: volume, hasRemovedLink: removedLinks.contains(item.state.identity),
                           isEmptied: isEmptied, isMoved: isMoved && item === root)
    }

    private func requireUnchanged(_ item: Item, _ descriptor: Int32, at path: String,
                                  removedLinks: Set<FileObjectIdentity>) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.readFailure(path) }
        guard isUnchanged(item, State(info), removedLinks),
              try Details(of: descriptor, item.kind, on: volume, at: path) == item.details else {
            throw FileManagerError.itemChangedSinceOperation(URL(exactPath: path))
        }
    }

    /// Opens a listed item, which must not have changed.
    fileprivate func open(_ item: Item, as name: String, in folder: Int32, at path: String,
                          removedLinks: Set<FileObjectIdentity> = []) throws -> FileExchange.OpenFile {
        let file = try Self.open(name, item.kind, in: folder, at: path)
        try requireUnchanged(item, file.descriptor, at: path, removedLinks: removedLinks)
        return file
    }

    /// Never follows a link. Without O_NONBLOCK, a pipe that replaced the item would wait for a writer.
    fileprivate static func open(_ name: String, _ kind: mode_t, in folder: Int32,
                                 at path: String) throws -> FileExchange.OpenFile {
        let options = kind == mode_t(S_IFLNK) ? O_SYMLINK : kind == mode_t(S_IFDIR) ? O_NOFOLLOW | O_DIRECTORY : O_NOFOLLOW
        let opened = openat(folder, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | options)
        guard opened >= 0 else { throw readFailure(path) }
        return FileExchange.OpenFile(opened)
    }

    /// Call it right after the failed call.
    private static func readFailure(_ path: String) -> Error {
        let code = errno, url = URL(exactPath: path)
        return FileManagerError.isFinding(code) ? FileManagerError.itemChangedSinceOperation(url)
            : FileManagerError.readFailed(url, code)
    }

    // MARK: Listing

    private struct Listing {
        let volume: Volume, device: dev_t, rootLength: Int
        let requiresRemoval: Bool
        let onEntry: (() throws -> Void)?
        let check: ((String, stat) throws -> Void)?
        var items: [[UInt8]: Item] = [:]

        mutating func add(_ name: String, in folder: Int32, at path: String, like names: Item?) throws -> Item {
            try onEntry?()
            var url: URL { URL(exactPath: path) }
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw readFailure(path) }
            let found = State(info), kind = found.identity.kind
            guard names == nil || names?.kind == kind else { throw FileManagerError.itemChangedSinceOperation(url) }
            // This also refuses another volume that is mounted on a folder.
            guard found.identity.device == device,
                  [mode_t(S_IFREG), mode_t(S_IFDIR), mode_t(S_IFLNK)].contains(kind) else {
                throw FileManagerError.unsupportedItem(url)
            }
            if requiresRemoval, faccessat(folder, name, _DELETE_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                throw FileManagerError.moveFailed(url, code)
            }
            if volume.storage != .supported {
                do { try FileExchange.requireNoOrdinaryAttributeFile(for: name, in: folder, at: url) }
                catch FileManagerError.destinationExists(let ordinary) {
                    throw names == nil ? FileManagerError.unsupportedItem(ordinary)
                        : FileManagerError.itemChangedSinceOperation(ordinary)
                }
            }
            let file = try VerifiedTree.open(name, kind, in: folder, at: path)
            defer { withExtendedLifetime(file) {} }
            if kind == mode_t(S_IFREG), found.size > 0, found.flags & UInt32(SF_DATALESS) != 0 {
                // Reading downloads the file, which changes its flags and times.
                var byte: UInt8 = 0
                guard pread(file.descriptor, &byte, 1, 0) >= 0 else {
                    let code = errno
                    throw FileManagerError.readFailed(url, code)
                }
            }
            // Listing a folder can also change it. Anything added after that is found by the next check.
            var listed = kind == mode_t(S_IFDIR) ? try VerifiedTree.names(in: file.descriptor, at: path) : []
            guard fstat(file.descriptor, &info) == 0 else { throw readFailure(path) }
            guard found.isSameItem(as: State(info), on: volume) else {
                throw FileManagerError.itemChangedSinceOperation(url)
            }
            try check?(path, info)
            let details = try Details(of: file.descriptor, kind, on: volume, at: path)
            if volume.storage != .supported {
                listed = try listed.filter { child in
                    guard VerifiedTree.isReserved(child) else { return true }
                    let childURL = URL(exactPath: path + "/" + child)
                    if try VerifiedTree.isAttributeFile(child, in: file.descriptor, at: childURL) { return false }
                    guard names != nil else { throw FileManagerError.unsupportedItem(childURL) }
                    return true
                }
            }
            let expected = names?.children.map(\.name) ?? listed
            var children: [Item] = []
            for (index, child) in expected.enumerated() {
                children.append(try add(child, in: file.descriptor, at: path + "/" + child, like: names?.children[index]))
            }
            // Every expected name led to its own item, so the count is enough. Only the message needs a name.
            guard listed.count == expected.count else {
                let known = Set(expected.flatMap {
                    [$0, $0.decomposedStringWithCanonicalMapping, $0.precomposedStringWithCanonicalMapping]
                }.map { Array($0.utf8) })
                let added = listed.first { !known.contains(Array($0.utf8)) }
                throw FileManagerError.itemChangedSinceOperation(added.map { URL(exactPath: path + "/" + $0) } ?? url)
            }
            let item = Item(name: name, state: State(info), details: details, children: children)
            items[Array(path.utf8.dropFirst(rootLength))] = item
            return item
        }
    }

    /// All exact names in an open folder, sorted by their bytes. It refuses two equal ones, which
    /// exFAT can list for two items, because then it is not clear what a name removes.
    private static func names(in folder: Int32, at path: String) throws -> [String] {
        let copy = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw readFailure(path) }
        guard let stream = fdopendir(copy) else {
            let failure = readFailure(path)
            close(copy)
            throw failure
        }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingCString: $0) }
            }
            guard let name else { throw FileManagerError.readFailed(URL(exactPath: path), EILSEQ) }
            if name != ".", name != ".." { names.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw readFailure(path) }
        if let duplicate = sortAndFindDuplicate(&names) {
            throw FileManagerError.unsupportedItem(URL(exactPath: path + "/" + duplicate))
        }
        return names
    }

    static func sortAndFindDuplicate(_ names: inout [String]) -> String? {
        names.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return zip(names, names.dropFirst()).first { $0.utf8.elementsEqual($1.utf8) }?.0
    }

    static func isReserved(_ name: String) -> Bool { name.utf8.starts(with: "._".utf8) }

    /// Scalars, because a combining mark after "._" is a part of the same Character.
    private static func owner(of attributeFile: String) -> String {
        String(attributeFile.unicodeScalars.dropFirst(2))
    }

    /// Whether the volume itself keeps the attributes of another item in this file "._name".
    static func isAttributeFile(_ name: String, in folder: Int32, at url: URL) throws -> Bool {
        let owner = owner(of: name)
        var info = stat()
        guard !owner.isEmpty, !isReserved(owner),
              fstatat(folder, owner, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        do { try FileExchange.requireNoOrdinaryAttributeFile(for: owner, in: folder, at: url) }
        catch FileManagerError.destinationExists { return false }
        return true
    }

    /// The system could overwrite an ordinary file "._name" with the attributes of "name".
    func requireNames(allowedOn target: Volume) throws {
        guard volume.storage == .supported, target.storage != .supported else { return }
        func check(_ item: Item, _ path: String) throws {
            if Self.isReserved(item.name) { throw FileManagerError.unsupportedItem(URL(exactPath: path)) }
            for child in item.children { try check(child, path + "/" + child.name) }
        }
        try check(root, path)
    }

    // MARK: Removing

    /// Removes exactly the listed items, each one before its folder. It stops at the first item that
    /// was changed, added or cannot be removed, and it never unlocks anything or changes permissions.
    /// Another app can still replace an item between its last check and its removal.
    /// Call `requireUnchanged` before it. It adds to `removedLinks` and throws only `TreeRemovalFailure`.
    func remove(removedLinks: inout Set<FileObjectIdentity>, calls: FileOperationCalls) throws {
        var hasRemoved = false
        // The open folders from the root down to the folder of the current item.
        var folders: [(name: String, file: FileExchange.OpenFile)] = []

        func failure(_ path: String, _ cause: Error) -> TreeRemovalFailure {
            TreeRemovalFailure(item: URL(exactPath: path), cause: cause, isUnchanged: !hasRemoved)
        }

        func requireRemovable(_ item: Item, as name: String, in folder: Int32, at path: String,
                              _ opened: FileExchange.OpenFile?) throws {
            let url = URL(exactPath: path), changed = FileManagerError.itemChangedSinceOperation(url)
            var above = parent.descriptor
            for (name, file) in folders {
                try FileExchange.requireLeads(name, in: above, to: file.descriptor, at: url, orThrow: changed)
                above = file.descriptor
            }
            if volume.storage != .supported {
                // The system removes its own "._name" together with "name", but this one is not its own.
                do { try FileExchange.requireNoOrdinaryAttributeFile(for: name, in: folder, at: url) }
                catch FileManagerError.destinationExists(let ordinary) {
                    throw FileManagerError.itemChangedSinceOperation(ordinary)
                }
            }
            if let opened {
                guard FileExchange.isEmpty(opened.descriptor) else {
                    let left = try Self.names(in: opened.descriptor, at: path).first
                    throw left.map { FileManagerError.itemChangedSinceOperation(URL(exactPath: path + "/" + $0)) } ?? changed
                }
                try FileExchange.requireLeads(name, in: folder, to: opened.descriptor, at: url, orThrow: changed)
                guard try Details(of: opened.descriptor, item.kind, on: volume, at: path) == item.details else { throw changed }
            } else {
                // Closed at once: a network volume only renames a removed file that is still open.
                _ = try open(item, as: name, in: folder, at: path, removedLinks: removedLinks)
            }
            // Not every volume changes these values together with an attribute, and some changes are
            // allowed above, so the attributes were compared first. This stays the last check.
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                let code = errno
                throw FileManagerError.failedCheck(code, at: url, changed)
            }
            guard isUnchanged(item, State(info), removedLinks, isEmptied: !item.children.isEmpty) else { throw changed }
        }

        func remove(_ item: Item, as name: String, in folder: Int32, at path: String, canBeGone: Bool) throws {
            var opened: FileExchange.OpenFile?
            defer { withExtendedLifetime(opened) {} }
            if item.kind == mode_t(S_IFDIR) {
                let file: FileExchange.OpenFile
                do { file = try open(item, as: name, in: folder, at: path, removedLinks: removedLinks) }
                catch { throw failure(path, error) }
                opened = file
                folders.append((name, file))
                // A volume can remove "._name" together with "name", so such files are always last.
                let reserved = item.children.filter { Self.isReserved($0.name) }
                let owners = volume.isMeasured || reserved.isEmpty ? [] : Set(item.children.map { Array($0.name.utf8) })
                for child in item.children.filter({ !Self.isReserved($0.name) }) + reserved {
                    try remove(child, as: child.name, in: file.descriptor, at: path + "/" + child.name,
                               canBeGone: Self.isReserved(child.name)
                                   && owners.contains(Array(Self.owner(of: child.name).utf8)))
                }
                folders.removeLast()
            }
            if canBeGone {
                var info = stat()
                if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return }
            }
            do { try requireRemovable(item, as: name, in: folder, at: path, opened) } catch { throw failure(path, error) }
            let flags = opened == nil ? 0 : AT_REMOVEDIR
            var code = calls.remove(folder, name, flags)
            // exFAT and FAT can find an item by both Unicode forms of its name, but remove it only
            // by the one that created it. Two items with the same listed name were already refused.
            if code == ENOENT, volume.isFAT, (try? requireRemovable(item, as: name, in: folder, at: path, opened)) != nil {
                let other = FileExchange.otherUnicodeForm(of: name)
                if !other.utf8.elementsEqual(name.utf8),
                   (try? requireRemovable(item, as: other, in: folder, at: path, opened)) != nil {
                    code = calls.remove(folder, other, flags)
                }
            }
            guard code == 0 else {
                // Only an item that is still there and unchanged proves that it was not removed.
                if !hasRemoved, (try? open(item, as: name, in: folder, at: path, removedLinks: removedLinks)) == nil {
                    hasRemoved = true
                }
                throw failure(path, FileManagerError.moveFailed(URL(exactPath: path), code))
            }
            hasRemoved = true
            if opened == nil, item.state.links > 1 { removedLinks.insert(item.state.identity) }
        }

        do { try parent.requireCurrent() } catch { throw failure(path, error) }
        try remove(root, as: name, in: parent.descriptor, at: path, canBeGone: false)
    }
}

/// Why a listed tree was not completely removed.
struct TreeRemovalFailure: Error {
    let item: URL
    /// It can name another item, for example one that was added to the folder `item`. If the system
    /// refused to remove `item`, it is `moveFailed` with that item and errno.
    let cause: Error
    /// True only if certainly nothing was removed. Otherwise the tree is incomplete, or may be.
    let isUnchanged: Bool
}

extension FileObjectIdentity: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(device)
        hasher.combine(inode)
    }
}

private extension VerifiedTree.Details {
    init(of descriptor: Int32, _ kind: mode_t, on volume: VerifiedTree.Volume, at path: String) throws {
        func failure(_ code: Int32) -> Error { FileManagerError.readFailed(URL(exactPath: path), code) }
        if kind == mode_t(S_IFLNK) {
            let target = Self.linkTarget(of: descriptor)
            guard target.code == 0 else { throw failure(target.code) }
            link = target.value
        }
        attributes = try Self.attributes(of: descriptor, on: volume, failure)
        if let size = attributes[VerifiedTree.finderInfoName] {
            // One more byte, so that a value that grew in the meantime is not accepted.
            var value = [UInt8](repeating: 0, count: size + 1)
            let count = fgetxattr(descriptor, "com.apple.FinderInfo", &value, value.count, 0, 0)
            guard count >= 0 else {
                let code = errno
                throw failure(code)
            }
            guard count == size else { throw failure(EAGAIN) }
            finderInfo = Data(value.prefix(count))
        }
        if attributes[Array("com.apple.quarantine".utf8)] != nil {
            do { quarantine = try FileQuarantine(of: descriptor, at: URL(exactPath: path))?.value }
            catch FileQuarantineError.failed(_, let code) { throw failure(code) }
        }
        if volume.keepsMetadata {
            accessList = try Self.accessList(of: descriptor, failure)
            if kind == mode_t(S_IFREG) { compression = try Self.compression(of: descriptor, failure) }
        }
    }

    private static func compression(of descriptor: Int32, _ failure: (Int32) -> Error) throws -> [Int]? {
        func size(_ name: String) throws -> Int? {
            let size = fgetxattr(descriptor, name, nil, 0, 0, XATTR_SHOWCOMPRESSION)
            let code = size < 0 ? errno : 0
            guard code == 0 || code == ENOATTR else { throw failure(code) }
            return code == 0 ? size : nil
        }
        guard let header = try size("com.apple.decmpfs") else { return nil }
        return [header, try size(XATTR_RESOURCEFORK_NAME) ?? -1]
    }

    /// The code is zero or errno.
    static func linkTarget(of descriptor: Int32) -> (value: [CChar], code: Int32) {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = freadlink(descriptor, &buffer, buffer.count)
        guard length >= 0 else { return ([], errno) }
        return length < buffer.count ? (Array(buffer.prefix(length)), 0) : ([], ENAMETOOLONG)
    }

    private static func attributes(of descriptor: Int32, on volume: VerifiedTree.Volume,
                                   _ failure: (Int32) -> Error) throws -> [[UInt8]: Int] {
        let length = flistxattr(descriptor, nil, 0, 0)
        guard length >= 0 else {
            let code = errno
            if code == ENOTSUP, volume.storage == .unknown { return [:] }
            throw failure(code)
        }
        guard length > 0 else { return [:] }
        // One more byte, so that a list that grew in the meantime is not accepted.
        var buffer = [CChar](repeating: 0, count: length + 1)
        let count = flistxattr(descriptor, &buffer, buffer.count, 0)
        guard count >= 0 else {
            let code = errno
            throw failure(code)
        }
        guard count == length else { throw failure(EAGAIN) }
        var result: [[UInt8]: Int] = [:]
        for name in buffer.prefix(count).split(separator: 0) {
            let size = fgetxattr(descriptor, Array(name) + [0], nil, 0, 0, 0)
            guard size >= 0 else {
                let code = errno
                throw failure(code)
            }
            result[name.map { UInt8(bitPattern: $0) }] = size
        }
        return result
    }

    private static func accessList(of descriptor: Int32, _ failure: (Int32) -> Error) throws -> [[String]] {
        guard let list = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            let code = errno
            if code == ENOENT { return [] }
            throw failure(code)
        }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        guard let text = acl_to_text(list, nil) else {
            let code = errno
            throw failure(code)
        }
        defer { acl_free(text) }
        return VerifiedTree.accessEntries(String(cString: text))
    }
}

extension VerifiedTree.Volume {
    init(of folder: FileExchange.Directory) throws {
        var volume = statfs()
        guard fstatfs(folder.descriptor, &volume) == 0 else {
            let code = errno
            throw FileManagerError.checkFailed(folder.url, code)
        }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        self.init(type: type, storage: FileQuarantine.Calls().storage(folder.descriptor),
                  isReadOnly: volume.f_flags & UInt32(MNT_RDONLY) != 0)
    }
}

/// Copies to another volume, and everything that has to be certain before a source is removed.
extension FileOperationEngine {
    /// Refuses sources that contain each other or are there twice, in any order. Otherwise one of
    /// them would be copied twice, and removing it would fail after the first removal.
    /// Different hard links of one file are separate sources.
    static func requireSeparate(_ sources: [URL]) throws {
        struct Place: Hashable { let item: FileObjectIdentity, folder: FileObjectIdentity?, name: [UInt8] }
        let identities = try sources.map {
            try FileObjectIdentity.capture(at: $0, orThrow: FileManagerError.sourceMissing($0))
        }
        let folders = Set(identities.filter { $0.kind == mode_t(S_IFDIR) })
        var places: Set<Place> = []
        for (source, identity) in zip(sources, identities) {
            // The real folders, because their paths can be spelled in different ways.
            guard let real = realpath(source.deletingLastPathComponent().path, nil) else {
                let code = errno
                throw FileManagerError.checkFailed(source, code)
            }
            defer { free(real) }
            var current = URL(exactPath: String(cString: real)), parent: FileObjectIdentity?
            while true {
                let folder = try FileObjectIdentity.capture(at: current, orThrow: FileManagerError.sourceMissing(source))
                if folders.contains(folder) { throw FileManagerError.unsafeDestination(source) }
                parent = parent ?? folder
                if current.path == "/" { break }
                current.deleteLastPathComponent()
            }
            let name = FileExchange.name(ofPath: source.path).folding(options: .caseInsensitive, locale: nil)
                .decomposedStringWithCanonicalMapping
            guard places.insert(Place(item: identity, folder: parent, name: Array(name.utf8))).inserted else {
                throw FileManagerError.unsafeDestination(source)
            }
        }
    }

    /// Room for the whole item, without counting on holes. The system can also free some space, but
    /// it is asked only when the space that is free now is not enough.
    static func requireSpace(_ bytes: Int64, in folder: FileExchange.Directory, for destination: URL) throws {
        do { try FileExchange.requireFreeSpace(bytes, in: folder, for: destination) }
        catch FileManagerError.writeFailed(let url, ENOSPC) {
            let available = try? URL(exactPath: folder.url.path)
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            guard let available, available > 0, UInt64(available) >= UInt64(bytes) + 1_024 * 1_024 else {
                throw FileManagerError.writeFailed(url, ENOSPC)
            }
        }
    }

    /// Copies a listed source to a free name in an open folder. It returns the list of the copy only
    /// if the system reported that it copied all data, the source has not changed, and the copy has
    /// the same items, sizes, attributes and quarantine. It does not compare contents.
    /// After a failure, the caller removes `created`, which must be empty at the beginning. A
    /// `LocalCopyExecutionFailure` names an item that may be ours but is not in `created`, so it stays.
    static func copyMoved(
        _ source: VerifiedTree, to name: String, in folder: FileExchange.Directory, on volume: VerifiedTree.Volume,
        index: Int, count: Int, byteOffset: Int64, totalBytes: Int64?, calls: FileOperationCalls,
        created: inout [CreatedCopyItem], onEntry: (() throws -> Void)? = nil,
        progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) throws -> VerifiedTree {
        let base = folder.url.path, destination = URL(exactPath: (base == "/" ? "" : base) + "/" + name)
        let path = destination.path
        try source.requireNames(allowedOn: volume)
        if volume.storage != .supported {
            try FileExchange.requireNoOrdinaryAttributeFile(for: name, in: folder.descriptor, at: destination)
        }
        try requireSpace(source.size, in: folder, for: destination)
        try folder.requireCurrent()
        do {
            switch source.root.kind {
            case mode_t(S_IFREG):
                try copyRegularFile(source.url, to: destination, size: source.size, index: index, count: count,
                                    byteOffset: byteOffset, totalBytes: totalBytes, quarantine: nil, prepared: nil,
                                    moved: source, calls: calls, created: &created, progress: progress)
            case mode_t(S_IFDIR):
                try copyDirectory(source.url, to: destination, index: index, count: count, byteOffset: byteOffset,
                                  totalBytes: totalBytes, itemSizes: [:], quarantine: nil, moved: source, calls: calls,
                                  created: &created, progress: progress)
            default:
                try copyMovedLink(of: source, at: source.path, to: name, in: folder.descriptor, at: path, created: &created)
            }
        } catch {
            if case FileManagerError.destinationExists(let url) = error, url.path.utf8.elementsEqual(path.utf8) { throw error }
            guard !created.contains(where: { $0.path.utf8.elementsEqual(path.utf8) }),
                  PathOccupancy.check(destination) != .free else { throw error }
            // This may be our new item, for example if the system did not open it. Without its record,
            // nothing proves that it is ours, so it stays and is only reported.
            throw (error as? LocalCopyExecutionFailure)?.addingAffectedPaths([destination], uncertainPaths: [destination])
                ?? LocalCopyExecutionFailure(error, disposition: .partialUncertain, affectedPaths: [destination],
                                             uncertainPaths: [destination])
        }
        try source.requireUnchanged(onEntry: onEntry)

        // By the bytes of the exact path that created each item.
        let own = Dictionary(created.map { (Array($0.path.utf8), $0) }, uniquingKeysWith: { $1 })
        func requireOwn(_ path: String, _ info: stat) throws {
            let isEmptyFile = (info.st_mode & S_IFMT) == S_IFREG && info.st_size == 0
            guard own[Array(path.utf8)]?.matches(info, ignoringInode: volume.isFAT && isEmptyFile) == true else {
                throw FileManagerError.itemChangedSinceOperation(URL(exactPath: path))
            }
        }
        func requireCreated(_ item: VerifiedTree.Item, _ below: String) throws {
            guard own[Array((path + below).utf8)] != nil else {
                throw FileManagerError.copyIncomplete(URL(exactPath: source.path + below))
            }
            for child in item.children { try requireCreated(child, below + "/" + child.name) }
        }
        try requireCreated(source.root, "")
        try copyFolderQuarantines(source.root, to: name, in: folder.descriptor, at: path, requireOwn)
        // On a volume that ignores the letter case, two folders of the source could become one.
        var folders: Set<FileObjectIdentity> = []
        let copy = try VerifiedTree(name, in: folder, on: volume, like: source, onEntry: onEntry) { path, info in
            try requireOwn(path, info)
            if (info.st_mode & S_IFMT) == S_IFDIR, !folders.insert(FileObjectIdentity(info)).inserted {
                throw FileManagerError.destinationExists(URL(exactPath: path))
            }
        }
        try source.requireComplete(copy)
        return copy
    }

    /// Writes the folders of complete copies, the deepest first, up to the folder that contains each
    /// copy. Their files were already written. Then every volume writes its own cache once.
    static func flush(_ copies: [VerifiedTree], calls: FileOperationCalls) throws {
        func flush(_ descriptor: Int32, isFolder: Bool, isFull: Bool = false, at path: String) throws {
            let unsupported = [ENOTSUP, ENOTTY, EINVAL]
            var code = calls.flush(descriptor, isFull)
            if isFull, unsupported.contains(code) { code = calls.flush(descriptor, false) }
            guard code == 0 || (isFolder && unsupported.contains(code)) else {
                throw FileManagerError.writeFailed(URL(exactPath: path), code)
            }
        }
        var files: [dev_t: (file: FileExchange.OpenFile, path: String)] = [:]
        func visit(_ item: VerifiedTree.Item, of copy: VerifiedTree, as name: String, in folder: Int32, at path: String) throws {
            let isFolder = item.kind == mode_t(S_IFDIR), device = item.state.identity.device
            guard isFolder || (item.kind == mode_t(S_IFREG) && files[device] == nil) else { return }
            let file = try copy.open(item, as: name, in: folder, at: path)
            defer { withExtendedLifetime(file) {} }
            guard isFolder else { return files[device] = (file, path) }
            for child in item.children {
                try visit(child, of: copy, as: child.name, in: file.descriptor, at: path + "/" + child.name)
            }
            try flush(file.descriptor, isFolder: true, at: path)
        }
        for copy in copies {
            try visit(copy.root, of: copy, as: copy.name, in: copy.parent.descriptor, at: copy.path)
        }
        var parents: Set<FileObjectIdentity> = [], devices: Set<dev_t> = []
        for copy in copies where parents.insert(try copy.parent.identity()).inserted {
            try flush(copy.parent.descriptor, isFolder: true, at: copy.parent.url.path)
        }
        for copy in copies where devices.insert(copy.root.state.identity.device).inserted {
            // Without any file, the folder has to be enough.
            if let (file, path) = files[copy.root.state.identity.device] {
                try flush(file.descriptor, isFolder: false, isFull: true, at: path)
            } else {
                try flush(copy.parent.descriptor, isFolder: true, isFull: true, at: copy.parent.url.path)
            }
        }
    }

    /// Returns the real path of `name` in `folder`. If `folder` is no longer at its original path,
    /// also adds its current `F_GETPATH` path and marks both places uncertain even if occupied.
    static func currentPlaces(of name: String, in folder: FileExchange.Directory) -> (places: [URL], uncertain: [URL]) {
        let base = folder.url.path
        let expected = URL(exactPath: (base == "/" ? "" : base) + "/" + name)
        if (try? folder.requireCurrent()) != nil {
            let uncertain = PathOccupancy.check(expected) == .occupied ? [] : [expected]
            return ([expected], uncertain)
        }
        if let moved = pathOfDirectory(folder.descriptor) {
            let movedBase = moved.path
            let actual = URL(exactPath: (movedBase == "/" ? "" : movedBase) + "/" + name)
            let places = actual.standardizedFileURL == expected.standardizedFileURL ? [expected] : [expected, actual]
            return (places, places)
        }
        return ([expected], [expected])
    }

    /// Builds a `.rollbackFailed` error with its cause, listing every place and uncertain place
    /// (including those from a `LocalCopyExecutionFailure` cause) in order, each once by `standardizedFileURL`.
    static func unclear(
        _ found: [(places: [URL], uncertain: [URL])], after cause: Error
    ) -> LocalCopyExecutionFailure {
        var affected: [URL] = []
        var uncertain: [URL] = []
        var seenAffected: Set<URL> = []
        var seenUncertain: Set<URL> = []
        func add(_ urls: [URL], to list: inout [URL], seen: inout Set<URL>) {
            for url in urls {
                let normalized = url.standardizedFileURL
                if seen.insert(normalized).inserted { list.append(normalized) }
            }
        }
        for entry in found {
            add(entry.places, to: &affected, seen: &seenAffected)
            add(entry.uncertain, to: &uncertain, seen: &seenUncertain)
        }
        if let known = cause as? LocalCopyExecutionFailure {
            add(known.affectedPaths, to: &affected, seen: &seenAffected)
            add(known.uncertainPaths, to: &uncertain, seen: &seenUncertain)
        }
        return LocalCopyExecutionFailure(
            FileManagerError.rollbackFailed(affected[0]), disposition: .rollbackFailed,
            affectedPaths: affected, uncertainPaths: uncertain
        ).addingCause(cause)
    }

    /// Rolls back a complete cross-volume copy strictly, only if all listed source items still exist
    /// with the same identity and the copy still matches its own list. Never copies data back.
    static func rollBackVolumeMove(_ moved: (source: VerifiedTree, copy: VerifiedTree),
                                   calls: FileOperationCalls) throws {
        func bothPlaces(after cause: Error) -> LocalCopyExecutionFailure {
            let copy = currentPlaces(of: moved.copy.name, in: moved.copy.parent)
            let source = currentPlaces(of: moved.source.name, in: moved.source.parent)
            let base = notReturned([nil], copy.places + source.places, after: cause)
            var seen = Set(base.uncertainPaths)
            let extraUncertain = (copy.uncertain + source.uncertain).filter {
                seen.insert($0.standardizedFileURL).inserted
            }
            return base.addingAffectedPaths([], uncertainPaths: extraUncertain)
        }
        do {
            try moved.copy.requireUnchanged()
            try moved.source.requireAllIdentitiesPresent()
        } catch {
            // Nothing of the copy was deleted; report both places.
            throw bothPlaces(after: error)
        }
        do {
            var links: Set<FileObjectIdentity> = []
            try moved.copy.remove(removedLinks: &links, calls: calls)
        } catch let failure as TreeRemovalFailure {
            if failure.isUnchanged {
                throw bothPlaces(after: failure.cause)
            }
            // Source is intact; report what remains of the copy at the destination.
            let copy = currentPlaces(of: moved.copy.name, in: moved.copy.parent)
            throw LocalCopyExecutionFailure(
                FileManagerError.rollbackFailed(copy.places[0]), disposition: .rollbackFailed,
                affectedPaths: copy.places, uncertainPaths: copy.uncertain
            ).addingCause(failure.cause)
        } catch {
            throw bothPlaces(after: error)
        }
    }

    /// Maps a staging path inside a hidden preparation folder to the final destination path,
    /// preserving `LocalCopyExecutionFailure` and findings unchanged.
    private static func withFinalVolumePath(_ error: Error, staging: URL, destination: URL) -> Error {
        switch error {
        case let error as FileManagerError: error.reported { $0.moved(from: staging, to: destination) }
        case let error as FileQuarantineError: error.reported { $0.moved(from: staging, to: destination) }
        default: error
        }
    }

    /// Prepares a verified cross-volume copy in a hidden sibling folder and publishes it over the
    /// occupied destination, either by atomic exchange or via `FileExchange.replace` on `ENOTSUP`.
    /// Discards the finished staging copy only through `rollBackVolumeMove`.
    static func replaceWithCopy(
        _ item: MovedFileOperationItem,
        _ originalSnapshot: FileTreeSnapshot,
        source: VerifiedTree,
        targetFolder: FileExchange.Directory,
        targetVolume: VerifiedTree.Volume,
        calls: FileOperationCalls,
        fault: FileOperationFault?,
        checkTarget: () throws -> Void,
        copy: (_ name: String, _ folder: FileExchange.Directory, _ destination: URL) throws -> VerifiedTree
    ) throws -> (copy: VerifiedTree, original: MovedFileOperationItem.Original, finish: () throws -> Void) {
        let destName = FileExchange.name(ofPath: FileExchange.fileSystemPath(item.destination))
        let base = targetFolder.url.path
        let real = URL(exactPath: (base == "/" ? "" : base) + "/" + destName)
        if targetVolume.storage != .supported {
            try FileExchange.requireNoOrdinaryAttributeFile(for: destName, in: targetFolder.descriptor, at: real)
        }
        let hidden = try FileExchange.Directory(newIn: targetFolder, for: item.destination)
        defer { withExtendedLifetime(hidden) {} }
        let aside = URL(exactPath: hidden.url.path + "/" + destName)

        func removeHiddenOrLeftBehind(after error: Error) -> Error {
            if hidden.removeIfListedEmpty(in: targetFolder) { return error }
            let hiddenPlaces = currentPlaces(of: FileExchange.name(ofPath: hidden.url.path), in: targetFolder)
            return FileExchange.leftBehind(hiddenPlaces.places[0], after: error)
                .addingAffectedPaths(hiddenPlaces.places, uncertainPaths: hiddenPlaces.uncertain)
        }

        let staged: VerifiedTree
        do {
            staged = try copy(destName, hidden, item.destination)
        } catch {
            let reported = withFinalVolumePath(error, staging: aside, destination: item.destination)
            throw removeHiddenOrLeftBehind(after: reported)
        }

        enum DiscardOutcome {
            case clean
            case leftBehind(places: [URL], uncertain: [URL])
            case rollbackFailed(LocalCopyExecutionFailure)
        }

        // A finished copy in H1 is never deleted in any way other than `performDiscard` / `discard`.
        func performDiscard(_ tree: VerifiedTree) -> DiscardOutcome {
            do {
                try rollBackVolumeMove((source, tree), calls: calls)
            } catch let rollbackError {
                let failure = rollbackError as? LocalCopyExecutionFailure
                    ?? unclear([
                        currentPlaces(of: tree.name, in: tree.parent),
                        currentPlaces(of: source.name, in: source.parent)
                    ], after: rollbackError)
                return .rollbackFailed(failure)
            }
            if hidden.removeIfListedEmpty(in: targetFolder) { return .clean }
            let hiddenPlaces = currentPlaces(of: FileExchange.name(ofPath: hidden.url.path), in: targetFolder)
            return .leftBehind(places: hiddenPlaces.places, uncertain: hiddenPlaces.uncertain)
        }

        func applyDiscard(_ outcome: DiscardOutcome, to error: Error) -> Error {
            switch outcome {
            case .clean:
                return error
            case .leftBehind(let places, let uncertain):
                return FileExchange.leftBehind(places[0], after: error)
                    .addingAffectedPaths(places, uncertainPaths: uncertain)
            case .rollbackFailed(let failure):
                let known = error as? LocalCopyExecutionFailure
                let path = failure.affectedPaths.first ?? aside
                let seenUncertain = Set(failure.uncertainPaths.map(\.standardizedFileURL))
                let extraUncertain = (known?.uncertainPaths ?? []).filter { !seenUncertain.contains($0.standardizedFileURL) }
                return LocalCopyExecutionFailure(
                    FileManagerError.rollbackFailed(path), disposition: .rollbackFailed,
                    affectedPaths: failure.affectedPaths, uncertainPaths: failure.uncertainPaths
                ).addingAffectedPaths(known?.affectedPaths ?? [], uncertainPaths: extraUncertain)
                    .addingCause(error)
                    .addingCause(failure)
            }
        }

        func discard(_ tree: VerifiedTree, after error: Error) -> Error {
            applyDiscard(performDiscard(tree), to: error)
        }

        do {
            try fault?("volumeReplaceStarting", item.source, item.destination)
            try LocalTransferControl.checkpoint()
            try calls.replacedOriginals?.add(real, originalSnapshot, as: destName, in: hidden.url, hidden.identity())
            try checkTarget()
            try targetFolder.requireCurrent()
            try staged.requireUnchanged()
            try originalSnapshot.requireCurrent(at: real, reportedAs: item.destination)
        } catch {
            throw discard(staged, after: error)
        }

        let code = calls.swap(aside, real)
        if code == ENOTSUP {
            let stagedSnapshot: FileTreeSnapshot
            let expectedParent: FileObjectIdentity
            do {
                stagedSnapshot = try FileTreeSnapshot.capture(at: staged.url)
                try staged.requireUnchanged()
                expectedParent = try targetFolder.identity()
            } catch {
                throw discard(staged, after: error)
            }
            let sourceQuarantine = source.root.details.quarantine.map { FileQuarantine(value: $0) }
            func isInHidden(_ url: URL) -> Bool {
                let hiddenPath = hidden.url.standardizedFileURL.path
                let candidate = url.standardizedFileURL.path
                return candidate == hiddenPath || candidate.isPath(below: hiddenPath)
            }
            func mapReplaceError(_ error: Error) -> Error {
                if case FileManagerError.moveFailed(let url, let code) = error,
                   code == ENOTSUP || isInHidden(url) {
                    return FileManagerError.moveFailed(item.source, code)
                }
                return withFinalVolumePath(error, staging: aside, destination: item.destination)
            }

            var discardOutcome: DiscardOutcome?
            let replaced: (published: FileTreeSnapshot, source: FileExchange.OpenFile?, original: FileExchange.Aside)
            do {
                replaced = try FileExchange.replace(
                    real, originalSnapshot, with: staged.url, stagedSnapshot,
                    isMove: true, expectedParent: expectedParent, quarantine: sourceQuarantine,
                    calls: calls, fault: fault,
                    discardStaged: {
                        discardOutcome = performDiscard(staged)
                    }
                )
            } catch {
                let mapped = mapReplaceError(error)
                let finalError: Error
                if let failure = mapped as? LocalCopyExecutionFailure, failure.disposition == .rollbackFailed {
                    finalError = unclear([
                        currentPlaces(of: destName, in: targetFolder),
                        currentPlaces(of: source.name, in: source.parent)
                    ], after: failure)
                } else {
                    finalError = mapped
                }
                if discardOutcome == nil {
                    discardOutcome = performDiscard(staged)
                }
                throw applyDiscard(discardOutcome ?? .clean, to: finalError)
            }

            // From here until the caller records the item, there is no cancellation, pause or original-path check.
            let copy: VerifiedTree
            if replaced.source == nil {
                copy = staged.moved(to: replaced.original.originalName, in: targetFolder)
            } else {
                do {
                    try fault?("volumeReplacePublished", item.source, item.destination)
                    let verified = try VerifiedTree(
                        replaced.original.originalName, in: targetFolder, on: targetVolume, like: source)
                    try replaced.published.requireCurrent(at: verified.url)
                    copy = verified
                } catch {
                    throw unclear([
                        currentPlaces(of: replaced.original.originalName, in: targetFolder),
                        currentPlaces(of: replaced.original.name, in: replaced.original.folder),
                        currentPlaces(of: staged.name, in: hidden),
                        currentPlaces(of: source.name, in: source.parent)
                    ], after: error)
                }
            }
            let original = MovedFileOperationItem.Original(url: replaced.original.url, snapshot: replaced.original.snapshot)
            var openSource = replaced.source
            let hasSecondCopy = openSource != nil
            let finish: () throws -> Void = {
                openSource = nil
                if hasSecondCopy {
                    try rollBackVolumeMove((source, staged), calls: calls)
                }
                if !hidden.removeIfListedEmpty(in: targetFolder) {
                    let hiddenPlaces = currentPlaces(of: FileExchange.name(ofPath: hidden.url.path), in: targetFolder)
                    throw FileExchange.leftBehind(
                        hiddenPlaces.places[0],
                        after: FileManagerError.itemChangedSinceOperation(hiddenPlaces.places[0])
                    ).addingAffectedPaths(hiddenPlaces.places, uncertainPaths: hiddenPlaces.uncertain)
                }
            }
            return (copy: copy, original: original, finish: finish)
        }
        guard code == 0 else {
            let moved = FileManagerError.moveFailed(item.source, code)
            guard staged.root.state.identity.matches(at: aside),
                  originalSnapshot.rootIdentity?.matches(at: real) == true else {
                throw unclear([
                    currentPlaces(of: destName, in: targetFolder),
                    currentPlaces(of: destName, in: hidden),
                    currentPlaces(of: source.name, in: source.parent)
                ], after: moved)
            }
            throw discard(staged, after: moved)
        }

        // From here until the caller records the item, there is no cancellation, pause or original-path check.
        let exchanged = (
            real: try? FileObjectIdentity.capture(at: real),
            aside: try? FileObjectIdentity.capture(at: aside)
        )
        do {
            try fault?("volumeReplacePublished", item.source, item.destination)
            guard staged.root.state.identity.matches(at: real) else {
                throw FileManagerError.itemChangedSinceOperation(item.destination)
            }
            try originalSnapshot.requireCurrent(at: aside, reportedAs: item.destination)
            return (
                copy: staged.moved(to: destName, in: targetFolder),
                original: MovedFileOperationItem.Original(url: aside, snapshot: originalSnapshot),
                finish: {}
            )
        } catch {
            if calls.swap(aside, real) == 0,
               exchanged.real?.matches(at: aside) == true,
               exchanged.aside?.matches(at: real) == true {
                throw discard(staged.moved(to: destName, in: hidden), after: error)
            }
            throw unclear([
                currentPlaces(of: destName, in: targetFolder),
                currentPlaces(of: destName, in: hidden),
                currentPlaces(of: source.name, in: source.parent)
            ], after: error)
        }
    }

    /// Rolls back a published cross-volume Replace by restoring the original from its hidden folder or Trash
    /// and strictly removing our unchanged copy only while all source identities remain present.
    static func rollBackVolumeReplace(
        _ moved: (source: VerifiedTree, copy: VerifiedTree),
        original: MovedFileOperationItem.Original,
        calls: FileOperationCalls,
        fault: FileOperationFault?
    ) throws -> [URL] {
        func originalPlaces() -> (places: [URL], uncertain: [URL]) {
            if original.isTrashed {
                let uncertain = PathOccupancy.check(original.url) == .occupied ? [] : [original.url]
                return ([original.url], uncertain)
            }
            let hiddenRel = FileExchange.name(ofPath: original.url.deletingLastPathComponent().path)
                + "/" + FileExchange.name(ofPath: original.url.path)
            return currentPlaces(of: hiddenRel, in: moved.copy.parent)
        }
        do {
            let copySnapshot = try FileTreeSnapshot.capture(at: moved.copy.url)
            try moved.copy.requireUnchanged()
            try original.snapshot.requireCurrent(at: original.url)
            try moved.source.requireAllIdentitiesPresent()
            let expectedParent = try moved.copy.parent.identity()
            try FileExchange.restore(
                original.url, original.snapshot, isTrashed: original.isTrashed,
                over: moved.copy.url, copySnapshot, expectedParent: expectedParent,
                calls: calls, fault: fault,
                removeCopy: { aside in
                    let stagedCopy = moved.copy.moved(to: aside.name, in: aside.folder)
                    try stagedCopy.requireUnchanged()
                    try moved.source.requireAllIdentitiesPresent()
                    var links: Set<FileObjectIdentity> = []
                    do {
                        try stagedCopy.remove(removedLinks: &links, calls: calls)
                    } catch let failure as TreeRemovalFailure {
                        throw failure.cause
                    }
                })
        } catch {
            throw unclear([
                currentPlaces(of: moved.copy.name, in: moved.copy.parent),
                originalPlaces(),
                currentPlaces(of: moved.source.name, in: moved.source.parent)
            ], after: error)
        }
        guard !original.isTrashed else { return [] }
        let hidden = original.url.deletingLastPathComponent()
        return removeHiddenFolder(hidden) ? [] : [PathOccupancy.check(original.url) == .free ? hidden : original.url]
    }

    struct PreparedVolumeUndo {
        let sourceFolder: FileExchange.Directory
        let sourceVolume: VerifiedTree.Volume
        let sourceName: String
        let listedDestination: VerifiedTree
    }

    /// Prepares a cross-volume item for Undo in phase 1 without writing anything.
    static func prepareVolumeUndoItem(
        _ item: MovedFileOperationItem, in batch: inout MoveBatch
    ) throws -> PreparedVolumeUndo {
        guard let folders = item.folders else {
            throw FileManagerError.itemChangedSinceOperation(item.destination)
        }
        let sourceFolder = try batch.heldFolder(item.source.deletingLastPathComponent(), expected: folders.source)
        let targetFolder = try batch.heldFolder(item.destination.deletingLastPathComponent(), expected: folders.target)
        let sourceVolume = try batch.volume(of: sourceFolder)
        let targetVolume = try batch.volume(of: targetFolder)
        if sourceVolume.isReadOnly {
            throw FileManagerError.writeFailed(item.source, EROFS)
        }
        let destName = item.name ?? FileExchange.name(ofPath: item.destination.path)
        let sourceName = FileExchange.name(ofPath: item.source.path)
        let listedDestination = try VerifiedTree(
            destName, in: targetFolder, on: targetVolume, requiresRemoval: true,
            onEntry: { try Task.checkCancellation() })
        guard listedDestination.root.state.identity == item.snapshot.rootIdentity else {
            throw FileManagerError.itemChangedSinceOperation(item.destination)
        }
        try listedDestination.requireNames(allowedOn: sourceVolume)
        if sourceVolume.storage != .supported {
            try FileExchange.requireNoOrdinaryAttributeFile(
                for: sourceName, in: sourceFolder.descriptor, at: item.source)
        }
        return PreparedVolumeUndo(
            sourceFolder: sourceFolder,
            sourceVolume: sourceVolume,
            sourceName: sourceName,
            listedDestination: listedDestination)
    }

    static func undoVolumeMove(
        _ item: MovedFileOperationItem, prepared: PreparedVolumeUndo, calls: FileOperationCalls,
        fault: FileOperationFault?, beforeWrite: () throws -> Void, onCleanDiscard: () -> Void
    ) throws {
        let listed = prepared.listedDestination, folder = prepared.sourceFolder, name = prepared.sourceName
        var partial: [URL] = []

        // The paths that the user knows must still lead to the open folders.
        func requireFolders() throws {
            for (url, held) in [(item.source, folder), (item.destination, listed.parent)] {
                let parent = url.deletingLastPathComponent()
                let changed = FileManagerError.itemChangedSinceOperation(parent)
                var info = stat()
                guard parent.path.withCString({ stat($0, &info) == 0 }) else {
                    let code = errno
                    throw FileManagerError.failedCheck(code, at: parent, changed)
                }
                guard try FileObjectIdentity(info) == held.identity() else { throw changed }
            }
        }
        // Only this allows removing what was copied back.
        func requireUntouched() throws {
            try listed.requireUnchanged()
            if let original = item.original { try original.snapshot.requireCurrent(at: original.url) }
        }
        func removeListed(_ tree: VerifiedTree, at url: URL) throws {
            var links: Set<FileObjectIdentity> = []
            do { try tree.remove(removedLinks: &links, calls: calls) } catch let failure as TreeRemovalFailure {
                if !failure.isUnchanged { partial.append(url) }
                throw failure.cause
            }
        }
        func unfinished(after error: Error, isCopyIncomplete: Bool = false) -> LocalCopyExecutionFailure {
            let copy = currentPlaces(of: name, in: folder)
            var found = [(places: copy.places, uncertain: isCopyIncomplete ? copy.places : copy.uncertain),
                         currentPlaces(of: listed.name, in: listed.parent)]
            if let original = item.original {
                let isThere = PathOccupancy.check(original.url) == .occupied
                found.append((places: [original.url], uncertain: isThere ? [] : [original.url]))
            }
            found.append((places: partial, uncertain: partial))
            return unclear(found, after: error)
        }

        try fault?("beforeVolumeUndoCopy", item.destination, item.source)
        try requireFolders()
        try beforeWrite()
        var created: [CreatedCopyItem] = []
        let copy: VerifiedTree
        do {
            copy = try copyMoved(
                listed, to: name, in: folder, on: prepared.sourceVolume, index: 0, count: 1, byteOffset: 0,
                totalBytes: nil, calls: calls, created: &created,
                onEntry: { try Task.checkCancellation() }, progress: { _ in })
        } catch {
            let isClean = created.isEmpty || ((try? requireUntouched()) != nil && (try? folder.identity()).map {
                removeCreated(created, in: folder.url, identity: $0, listsFolders: true)
            } == true)
            guard isClean, !(error is LocalCopyExecutionFailure) else {
                throw unfinished(after: error, isCopyIncomplete: true)
            }
            onCleanDiscard()
            throw error
        }
        do {
            try flush([copy], calls: calls)
            try fault?("beforeVolumeUndoFinishing", item.destination, item.source)
            try Task.checkCancellation()
            // From here on, this item cannot be cancelled.
            try fault?("afterVolumeUndoFinishing", item.destination, item.source)
            try listed.requireUnchanged(requiresRemoval: true)
            if let original = item.original { try original.snapshot.requireCurrent(at: original.url) }
            try listed.requireComplete(copy)
            try requireFolders()
            try copy.requireUnchanged() // U-N6
            if let original = item.original {
                try FileExchange.restore(
                    original.url, original.snapshot, isTrashed: original.isTrashed, over: listed.url, item.snapshot,
                    expectedParent: try listed.parent.identity(), calls: calls, fault: fault,
                    removeCopy: { aside in
                        let staged = listed.moved(to: aside.name, in: aside.folder)
                        try staged.requireUnchanged()
                        try requireFolders() // U-N10
                        try copy.requireUnchanged() // U-N5
                        try removeListed(staged, at: aside.url)
                    })
            } else {
                try removeListed(listed, at: listed.url)
            }
        } catch let cause {
            guard partial.isEmpty, !(cause is LocalCopyExecutionFailure) else { throw unfinished(after: cause) }
            do {
                try copy.requireUnchanged()
                try requireUntouched()
                try removeListed(copy, at: copy.url)
            } catch { throw unfinished(after: cause) }
            onCleanDiscard() // U-N3
            throw cause
        }
    }

    /// Builds the error after source removal stopped at or after the first deletion or uncertain result.
    /// Nothing is rolled back and no Undo is created.
    static func partialRemovalFailure(
        failedItem: URL, cause: Error, removedSources: [URL], partialSource: URL?,
        untouchedSources: [URL], records: [MoveRecord],
        heldTarget: FileExchange.Directory? = nil,
        extraAffected: [URL] = [], extraUncertain: [URL] = []
    ) -> LocalCopyExecutionFailure {
        let removedText = removedSources.isEmpty ? "—" : removedSources.map(\.path).joined(separator: ", ")
        let partialText = partialSource?.path ?? "—"
        let untouchedText = untouchedSources.isEmpty ? "—" : untouchedSources.map(\.path).joined(separator: ", ")
        let error = FileManagerError.partialMoveRemoval(
            item: failedItem, reason: cause.localizedDescription,
            removed: removedText, partial: partialText, untouched: untouchedText)
        var affected: [URL] = []
        var uncertain: [URL] = []
        var seenAffected: Set<URL> = []
        var seenUncertain: Set<URL> = []
        func add(_ url: URL, uncertain isUncertain: Bool) {
            let normalized = url.standardizedFileURL
            if seenAffected.insert(normalized).inserted { affected.append(normalized) }
            if isUncertain, seenUncertain.insert(normalized).inserted { uncertain.append(normalized) }
        }
        func addPlaces(_ places: (places: [URL], uncertain: [URL])) {
            let uncertainSet = Set(places.uncertain.map(\.standardizedFileURL))
            for place in places.places {
                add(place, uncertain: uncertainSet.contains(place.standardizedFileURL))
            }
        }
        for record in records {
            if let moved = record.volumeMove {
                addPlaces(currentPlaces(of: moved.copy.name, in: moved.copy.parent))
            } else if let resolved = record.resolved {
                let destName = FileExchange.name(ofPath: resolved.destination.path)
                if let heldTarget {
                    addPlaces(currentPlaces(of: destName, in: heldTarget))
                } else {
                    let dest = record.realDestination ?? resolved.destination
                    add(dest, uncertain: PathOccupancy.check(dest) != .occupied)
                }
            } else {
                let destName = FileExchange.name(ofPath: record.destination.path)
                if let heldTarget {
                    addPlaces(currentPlaces(of: destName, in: heldTarget))
                } else {
                    let realDest = record.realDestination ?? record.destination
                    add(realDest, uncertain: PathOccupancy.check(realDest) != .occupied)
                }
            }
            if let original = record.resolved?.original {
                add(original.url, uncertain: PathOccupancy.check(original.url) != .occupied)
            }
        }
        if let partialSource {
            add(partialSource, uncertain: true)
        }
        let extraUncertainSet = Set(extraUncertain.map(\.standardizedFileURL))
        for place in extraAffected {
            add(place, uncertain: extraUncertainSet.contains(place.standardizedFileURL))
        }
        for place in extraUncertain {
            add(place, uncertain: true)
        }
        return LocalCopyExecutionFailure(error, disposition: .partialUncertain,
                                         affectedPaths: affected, uncertainPaths: uncertain)
    }

    // MARK: Parts of a copy

    /// Called when everything else below the folder is copied.
    static func copyMovedLinks(of source: VerifiedTree, in folder: String, to destination: String,
                               created: inout [CreatedCopyItem]) throws {
        let links = source.item(at: folder)?.children.filter { $0.kind == mode_t(S_IFLNK) } ?? []
        guard !links.isEmpty else { return }
        let opened = open(destination, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else {
            let code = errno
            throw FileManagerError.writeFailed(URL(exactPath: destination), code)
        }
        let directory = FileExchange.OpenFile(opened)
        defer { withExtendedLifetime(directory) {} }
        for link in links {
            try LocalTransferControl.checkpoint()
            try copyMovedLink(of: source, at: folder + "/" + link.name, to: link.name, in: directory.descriptor,
                              at: destination + "/" + link.name, created: &created)
        }
    }

    /// `copyfile` can remove a link by its path after an error, so this uses only open links.
    private static func copyMovedLink(of source: VerifiedTree, at path: String, to name: String, in folder: Int32,
                                      at destinationPath: String, created: inout [CreatedCopyItem]) throws {
        let sourceURL = URL(exactPath: path), destination = URL(exactPath: destinationPath)
        let details = source.item(at: path)?.details
        guard let target = details?.link else { throw FileManagerError.copySourceChanged(sourceURL) }
        let link = try VerifiedTree.open(path, mode_t(S_IFLNK), in: AT_FDCWD, at: path)
        defer { withExtendedLifetime(link) {} }
        try source.requireUnchanged(link.descriptor, at: path)
        guard symlinkat(target + [0], folder, name) == 0 else {
            let code = errno
            throw code == EEXIST ? FileManagerError.destinationExists(destination)
                : FileManagerError.writeFailed(destination, code)
        }
        let copy = try VerifiedTree.open(name, mode_t(S_IFLNK), in: folder, at: destinationPath)
        // Nothing can tell our new link from an equal one that replaced it, but never another item.
        let copied = VerifiedTree.Details.linkTarget(of: copy.descriptor)
        guard copied.code == 0 else { throw FileManagerError.readFailed(destination, copied.code) }
        guard copied.value == target else { throw FileManagerError.itemChangedSinceOperation(destination) }
        defer {
            var info = stat()
            if fstat(copy.descriptor, &info) == 0 { created.append(CreatedCopyItem(path: destinationPath, info: info)) }
        }
        try copyContents(from: link.descriptor, to: copy.descriptor, requiresAttributes: true, isMove: true,
                         copiesData: false, failure: { FileManagerError.copying(sourceURL, to: destination, $0) },
                         progress: { _ in })
        try setQuarantine(details?.quarantine.map { FileQuarantine(value: $0) }, of: copy.descriptor, at: destination)
        guard fsync(copy.descriptor) == 0 else {
            let code = errno
            throw FileManagerError.writeFailed(destination, code)
        }
        try source.requireUnchanged(link.descriptor, at: path)
    }

    static func requireSize(_ size: off_t, of copy: Int32, at destination: URL) throws {
        var info = stat()
        guard fstat(copy, &info) == 0 else {
            let code = errno
            throw FileManagerError.writeFailed(destination, code)
        }
        guard info.st_size == size else { throw FileManagerError.itemChangedSinceOperation(destination) }
    }

    /// `copyfile` changes the time and agent of a quarantine, so its exact value is set again. A
    /// read-only copy has to be writable for a moment. Use this only for an open copy of our own.
    static func setQuarantine(_ quarantine: FileQuarantine?, of copy: Int32, at destination: URL) throws {
        guard let quarantine else { return }
        func requireMode(_ mode: mode_t) throws {
            var info = stat()
            let code = fchmod(copy, mode) == 0 && fstat(copy, &info) == 0 ? 0 : errno
            guard code == 0, info.st_mode & 0o7777 == mode else {
                throw FileManagerError.writeFailed(destination, code == 0 ? EPERM : code)
            }
        }
        var info = stat()
        guard fstat(copy, &info) == 0 else {
            let code = errno
            throw FileManagerError.writeFailed(destination, code)
        }
        let mode = info.st_mode & 0o7777, isReadOnly = mode & mode_t(S_IWUSR) == 0
        if isReadOnly { try requireMode(mode | mode_t(S_IWUSR)) }
        let result = Result { try quarantine.mark(copy, destination.path) }
        if isReadOnly { try requireMode(mode) }
        // Without the quarantine, the only copy would no longer have one.
        guard try result.get() else { throw FileQuarantineError.failed(path: destination.path, code: ENOTSUP) }
    }

    /// Folders get their exact quarantine only when their contents and permissions are complete.
    private static func copyFolderQuarantines(_ item: VerifiedTree.Item, to name: String, in folder: Int32,
                                              at path: String, _ requireOwn: (String, stat) throws -> Void) throws {
        guard item.kind == mode_t(S_IFDIR) else { return }
        let copy = try VerifiedTree.open(name, item.kind, in: folder, at: path)
        defer { withExtendedLifetime(copy) {} }
        var info = stat()
        guard fstat(copy.descriptor, &info) == 0 else {
            let code = errno
            throw FileManagerError.checkFailed(URL(exactPath: path), code)
        }
        try requireOwn(path, info)
        for child in item.children {
            try copyFolderQuarantines(child, to: child.name, in: copy.descriptor, at: path + "/" + child.name, requireOwn)
        }
        try setQuarantine(item.details.quarantine.map { FileQuarantine(value: $0) }, of: copy.descriptor,
                          at: URL(exactPath: path))
    }
}

/// Tracks batch-wide byte and item progress for `FileOperationEngine.move`.
/// Never reads files, waits, checks cancellation, or invokes callbacks while holding `lock`.
final class MoveProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let totalItems: Int
    private var planned: [Int64?]
    private var totalBytesStorage: Int64 = 0
    private var copiedBytes: Int64 = 0
    private var reportedBytes: Int64 = 0
    private var completedItems: Int = 0

    init(totalItems: Int) {
        self.totalItems = totalItems
        self.planned = Array(repeating: nil, count: max(totalItems, 0))
    }

    var totalBytes: Int64 {
        lock.withLock { totalBytesStorage }
    }

    func plannedSize(at index: Int) -> Int64? {
        lock.withLock { planned.indices.contains(index) ? planned[index] : nil }
    }

    func plan(index: Int, size: Int64) {
        lock.withLock {
            guard planned.indices.contains(index), planned[index] == nil else { return }
            let clamped = min(max(size, 0), Int64.max - totalBytesStorage)
            planned[index] = clamped
            totalBytesStorage += clamped
        }
    }

    func planInitial(sources: [URL], targetDevice: dev_t?) throws {
        guard let targetDevice else { return }
        for (index, source) in sources.enumerated() {
            var info = stat()
            guard source.path.withCString({ lstat($0, &info) == 0 }), info.st_dev != targetDevice else { continue }
            let size = try Self.measure(source)
            plan(index: index, size: size)
        }
    }

    func planOnUnexpectedEXDEV(at index: Int, listedSize: Int64, sources: [URL]) throws {
        guard plannedSize(at: index) == nil else { return }
        plan(index: index, size: listedSize)
        guard index + 1 < sources.count else { return }
        for next in (index + 1)..<sources.count {
            guard plannedSize(at: next) == nil else { continue }
            let size = try Self.measure(sources[next])
            plan(index: next, size: size)
        }
    }

    func reportCopied(_ copied: Int64, for index: Int) -> FileOperationProgress {
        lock.withLock {
            let budget = (planned.indices.contains(index) ? planned[index] : nil) ?? 0
            reportedBytes = max(reportedBytes, copiedBytes + min(max(copied, 0), budget))
            return currentReportLocked()
        }
    }

    func finishCopy(at index: Int) -> FileOperationProgress {
        lock.withLock {
            let budget = (planned.indices.contains(index) ? planned[index] : nil) ?? 0
            copiedBytes += budget
            reportedBytes = max(reportedBytes, copiedBytes)
            return currentReportLocked()
        }
    }

    func finishWithoutCopy(at index: Int) -> FileOperationProgress {
        lock.withLock {
            if planned.indices.contains(index), let size = planned[index] {
                totalBytesStorage -= size
                planned[index] = nil
            }
            completedItems += 1
            return currentReportLocked()
        }
    }

    func finishRemoval() -> FileOperationProgress {
        lock.withLock {
            completedItems += 1
            return currentReportLocked()
        }
    }

    func currentReport() -> FileOperationProgress {
        lock.withLock { currentReportLocked() }
    }

    private func currentReportLocked() -> FileOperationProgress {
        if totalBytesStorage == 0 {
            return FileOperationProgress(kind: .move, completed: completedItems, total: totalItems)
        }
        return FileOperationProgress(
            kind: .move, completed: completedItems, total: totalItems,
            completedBytes: reportedBytes, totalBytes: totalBytesStorage)
    }

    private static func measure(_ source: URL) throws -> Int64 {
        try LocalTransferControl.checkpoint()
        do {
            let sizes = try FileOperationEngine.itemSizes(in: source, onEntry: { try LocalTransferControl.checkpoint() })
            var sum: Int64 = 0
            for value in sizes.values where value > 0 {
                let (next, overflow) = sum.addingReportingOverflow(value)
                sum = overflow ? .max : next
            }
            return sum
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return 0
        }
    }
}
