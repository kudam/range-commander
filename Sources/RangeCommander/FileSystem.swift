import Foundation
import Darwin
import UniformTypeIdentifiers

enum PanelID: Hashable {
    case left
    case right

    var title: String {
        L10n.string(self == .left ? "panel.left" : "panel.right")
    }
}

extension String {
    /// What follows `root` and a slash in this path, or nil, also for the root itself (#271).
    /// The slash is compared by its scalar: a name that starts with a combining mark joins it into
    /// one Character, so `hasPrefix(root + "/")` would miss that child. The root matches by its exact
    /// scalars or, as before, by Characters, which accept another Unicode form of its name. A
    /// trailing slash of `root` is ignored, so "/" holds every absolute path.
    func pathBelow(_ root: String) -> String? {
        let root = root.hasSuffix("/") ? String(root.dropLast()) : root
        let rest: Substring.UnicodeScalarView
        if unicodeScalars.starts(with: root.unicodeScalars) {
            rest = unicodeScalars.dropFirst(root.unicodeScalars.count)
        } else if hasPrefix(root) {
            rest = dropFirst(root.count).unicodeScalars
        } else {
            return nil
        }
        let below = rest.dropFirst()
        guard rest.first == "/", !below.isEmpty else { return nil }
        return String(below)
    }

    func isPath(below root: String) -> Bool { pathBelow(root) != nil }
}

extension [String] {
    /// True if `isPath(below:)` holds for any two of these paths. Each path only looks up the folders
    /// above it, so the cost grows with the number of paths and not with its square (#278).
    /// `compared` is called for every lookup. Only tests use it, to count them.
    func containsPathBelowAnother(compared: () -> Void = {}) -> Bool {
        // Equal keys are equal in any Unicode form. `isPath(below:)` then decides about the exact one.
        let roots = Dictionary(grouping: self) { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        return contains { path in
            let scalars = path.unicodeScalars
            return scalars.indices.contains { index in
                guard scalars[index] == "/" else { return false }
                compared()
                return roots[String(scalars[..<index])]?.contains { path.isPath(below: $0) } == true
            }
        }
    }
}

enum FileSelectionSize: Hashable, Sendable {
    case folder
    case knownRegularFile(Int64)
    case unavailable
}

struct FileEntry: Identifiable, Hashable, Sendable {
    let url: URL
    let isDirectory: Bool
    let isHidden: Bool
    let size: Int64
    /// Loaded metadata only; links and special items never contribute file bytes.
    let selectionSize: FileSelectionSize
    let modified: Date?
    let created: Date?
    let permissions: UInt16?
    /// Local: the item is a link (its other values describe the target). Remote: the entry is
    /// a link, neither a folder nor a file, which only Return or a selected download follows.
    let isSymbolicLink: Bool
    private let displayKindOverride: String?
    private let displaySizeOverride: String?

    var id: String { url.standardizedFileURL.path }
    var name: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
    var kind: String {
        if isDirectory { return L10n.string("file.directory") }
        if let displayKindOverride, displayKindOverride != L10n.string("file.file") { return displayKindOverride }
        return Self.kind(forExtension: url.pathExtension)
    }

    static func kind(forExtension extension: String) -> String {
        let ext = `extension`.lowercased()
        guard !ext.isEmpty else { return L10n.string("file.file") }
        if ext == "txt" { return L10n.string("file.plainText") }
        if ext == "bin" { return L10n.string("file.binary") }
        guard let description = UTType(filenameExtension: ext)?.localizedDescription,
              !["text", "data", "file"].contains(description.lowercased()) else {
            return L10n.string("file.extension", ext.uppercased())
        }
        return description.prefix(1).uppercased() + description.dropFirst()
    }

    var displayKind: String { isSymbolicLink ? L10n.string("file.link") : kind }

    init(url: URL, displayKind: String? = nil, includeExtendedMetadata: Bool = false) throws {
        let values = try url.resourceValues(forKeys: [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isRegularFileKey,
            .isHiddenKey,
            .fileSizeKey,
            .contentModificationDateKey
        ])
        let resolvedValues = values.isSymbolicLink == true
            ? try? url.resolvingSymlinksInPath().resourceValues(forKeys: [
                .isDirectoryKey,
                .fileSizeKey,
                .contentModificationDateKey
            ])
            : nil
        self.isSymbolicLink = values.isSymbolicLink == true
        self.url = url.standardizedFileURL
        self.isDirectory = resolvedValues?.isDirectory ?? values.isDirectory ?? false
        self.isHidden = values.isHidden ?? false
        self.size = Int64(resolvedValues?.fileSize ?? values.fileSize ?? 0)
        if values.isSymbolicLink == true {
            self.selectionSize = .unavailable
        } else if values.isDirectory == true {
            self.selectionSize = .folder
        } else if values.isRegularFile == true, let size = values.fileSize, size >= 0 {
            self.selectionSize = .knownRegularFile(Int64(size))
        } else {
            self.selectionSize = .unavailable
        }
        self.modified = resolvedValues?.contentModificationDate ?? values.contentModificationDate
        // Opt-in columns only: the directory worker calls this off the main thread.
        // One lstat supplies both fields, without following a link outside the listing.
        var info = stat()
        if includeExtendedMetadata, url.withUnsafeFileSystemRepresentation({ path in
            path.map { lstat($0, &info) } ?? -1
        }) == 0 {
            self.created = info.st_birthtimespec.tv_sec == 0 ? nil : Date(
                timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec)
                    + TimeInterval(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            )
            self.permissions = UInt16(info.st_mode & 0o7777)
        } else {
            self.created = nil
            self.permissions = nil
        }
        self.displayKindOverride = displayKind
        self.displaySizeOverride = nil
    }

    init(remoteURL: URL, name: String, isDirectory: Bool, size: Int64?, modified: Date?, displayKind: String? = nil, displaySize: String? = nil, isRegularFile: Bool = true, created: Date? = nil, permissions: UInt16? = nil, isSymbolicLink: Bool = false) {
        self.isSymbolicLink = isSymbolicLink
        self.url = remoteURL
        self.isDirectory = isDirectory
        self.isHidden = false
        self.size = size ?? 0
        if isDirectory {
            self.selectionSize = .folder
        } else if isRegularFile, let size, size >= 0 {
            self.selectionSize = .knownRegularFile(size)
        } else {
            self.selectionSize = .unavailable
        }
        self.modified = modified
        self.created = created
        self.permissions = permissions
        self.displayKindOverride = displayKind
        self.displaySizeOverride = displaySize ?? (size == nil ? "—" : nil)
    }

    var displaySize: String {
        if let displaySizeOverride { return displaySizeOverride }
        guard !isDirectory else { return "—" }
        return Self.formattedSize(size)
    }

    /// The single place that turns a byte count into text, for the Size column, calculated
    /// folder sizes (#206) and every other size the app shows (#245). Below 1000 bytes the
    /// file-style formatter shows plain bytes, but its Czech text lacks the 2–4 plural form
    /// and it writes 0 as kilobytes, so those values use the `size.bytes` plural instead.
    static func formattedSize(_ size: Int64, locale: Locale = .current) -> String {
        if (0..<1000).contains(size) { return L10n.string("size.bytes", locale: locale, size) }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var displayModified: String {
        guard let modified else { return "—" }
        return modified.formatted(date: .numeric, time: .shortened)
    }

    var displayCreated: String {
        created?.formatted(date: .numeric, time: .shortened) ?? "—"
    }

    var displayPermissions: String {
        permissions.map { String(format: "%04o", Int($0)) } ?? "—"
    }

    var fileExtension: String { isDirectory ? "" : url.pathExtension }
    var displayExtension: String { fileExtension.isEmpty ? "—" : fileExtension }
}

/// Finder stores tag names and their colour index in a binary property-list xattr.
struct FinderTag: Equatable, Hashable, Sendable {
    let name: String
    let color: Int

    init(name: String, color: Int) { self.name = name; self.color = color }
    init(storedValue: String) {
        let parts = storedValue.split(separator: "\n", omittingEmptySubsequences: false)
        if parts.count == 2, let color = Int(parts[1]), (0...7).contains(color) {
            self.init(name: String(parts[0]), color: color)
        } else { self.init(name: storedValue, color: 0) }
    }
    var storedValue: String { "\(name)\n\(color)" }
}

enum FinderTagColor: Int, CaseIterable, Sendable {
    case gray = 1, green, purple, blue, yellow, red, orange
    var name: String {
        switch self {
        case .gray: "Gray"
        case .green: "Green"
        case .purple: "Purple"
        case .blue: "Blue"
        case .yellow: "Yellow"
        case .red: "Red"
        case .orange: "Orange"
        }
    }
    var title: String { L10n.string("tags.color.\(name.lowercased())") }
}

struct FinderTagService: Sendable {
    static let attribute = "com.apple.metadata:_kMDItemUserTags"
    var mounts: @Sendable () throws -> [MountedVolume] = { try MountedVolumeTable.read() }

    /// Mount records only, including the longest matching mount. No server probe.
    static func supports(_ url: URL, mounts: [MountedVolume]) -> Bool {
        guard url.isFileURL, !url.path.hasPrefix("/.__range_commander_archive_entries__/") else { return false }
        let path = FileDropPlanner.physicalSystemAliasURL(url.standardizedFileURL).path
        return mounts.filter {
            let root = FileDropPlanner.physicalSystemAliasURL($0.url.standardizedFileURL).path
            return root == "/" || path == root || path.isPath(below: root)
        }.max { $0.url.path.count < $1.url.path.count }?.isLocal == true
    }

    func read(at url: URL) throws -> [FinderTag] {
        let descriptor = try openLocalItem(url, mounts: mounts())
        defer { close(descriptor) }
        return try read(descriptor: descriptor)
    }

    /// Each selected item is updated independently; a failure never rolls back
    /// unrelated metadata or overwrites the file's contents. Report partial errors.
    func update(at url: URL, color: FinderTagColor, name: String, adding: Bool) throws {
        let descriptor = try openLocalItem(url, mounts: mounts())
        defer { close(descriptor) }
        var tags = try read(descriptor: descriptor)
        if adding {
            if !tags.contains(where: { $0.color == color.rawValue && ($0.name == name || $0.name == color.name || $0.name == color.title) }) {
                tags.append(FinderTag(name: name, color: color.rawValue))
            }
        } else {
            tags.removeAll { $0.color == color.rawValue && ($0.name == name || $0.name == color.name || $0.name == color.title) }
        }
        let legacy = adding ? nil : try finderInfo(descriptor: descriptor)
        let clearsLegacy = legacy.map { Int(($0[9] & 0x0e) >> 1) == color.rawValue } ?? false
        let data = try PropertyListSerialization.data(fromPropertyList: tags.map(\.storedValue), format: .binary, options: 0)
        let result = data.withUnsafeBytes { fsetxattr(descriptor, Self.attribute, $0.baseAddress, $0.count, 0, 0) }
        guard result == 0 else { throw posixError() }
        if clearsLegacy, var info = legacy {
            // The classic Finder label occupies only these three flag bits.
            // Keep type/creator codes and every other FinderInfo flag intact.
            info[9] &= 0xf1
            let result = info.withUnsafeBytes { fsetxattr(descriptor, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }
            guard result == 0 else { throw posixError() }
        }
    }

    private func finderInfo(descriptor: Int32) throws -> Data? {
        var data = Data(count: 32)
        let count = data.withUnsafeMutableBytes { fgetxattr(descriptor, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }
        if count < 0, errno == ENOATTR { return nil }
        guard count >= 0 else { throw posixError() }
        guard count == 32 else { throw ItemInformationError.itemUnavailable }
        return data
    }

    private func legacyTags(descriptor: Int32) throws -> [FinderTag] {
        guard let info = try finderInfo(descriptor: descriptor),
              let color = FinderTagColor(rawValue: Int((info[9] & 0x0e) >> 1)) else { return [] }
        return [FinderTag(name: color.name, color: color.rawValue)]
    }

    private func read(descriptor: Int32) throws -> [FinderTag] {
        let size = fgetxattr(descriptor, Self.attribute, nil, 0, 0, 0)
        if size < 0, errno == ENOATTR { return try legacyTags(descriptor: descriptor) }
        guard size >= 0 else { throw posixError() }
        // The filesystem limits xattrs, but do not allocate from untrusted metadata.
        guard size <= 1_048_576 else { throw ItemInformationError.itemUnavailable }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { fgetxattr(descriptor, Self.attribute, $0.baseAddress, $0.count, 0, 0) }
        guard count >= 0 else { throw posixError() }
        data.count = count
        guard let values = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String] else {
            throw ItemInformationError.itemUnavailable
        }
        return values.isEmpty ? try legacyTags(descriptor: descriptor) : values.map(FinderTag.init(storedValue:))
    }

    private func openLocalItem(_ url: URL, mounts: [MountedVolume]) throws -> Int32 {
        let physical = FileDropPlanner.physicalSystemAliasURL(url.standardizedFileURL)
        guard Self.supports(physical, mounts: mounts) else { throw ItemInformationError.itemUnavailable }
        // Walk with openat/O_NOFOLLOW: a local symlink must never cause passive
        // metadata IO on its target, and a replaced path cannot redirect the write.
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        var prefix = URL(fileURLWithPath: "/", isDirectory: true)
        let components = physical.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            prefix.appendPathComponent(component)
            guard Self.supports(prefix, mounts: mounts) else {
                close(descriptor); throw ItemInformationError.itemUnavailable
            }
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
                | (index < components.count - 1 ? O_DIRECTORY : 0)
            let next = openat(descriptor, component, flags)
            let error = errno
            close(descriptor)
            guard next >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
            descriptor = next
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else {
            close(descriptor); throw ItemInformationError.itemUnavailable
        }
        return descriptor
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

struct ItemInformation: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case file
        case folder
        case symbolicLink
        case other
    }

    let name: String
    let path: String
    let kind: Kind
    let logicalSize: Int64?
    let creationDate: Date?
    let modificationDate: Date?
    let symbolicLinkTarget: String?
    var tags: [FinderTag]? = nil
    var owner: String? = nil
    var group: String? = nil
    var mode: UInt16? = nil
}

enum ItemInformationError: Error, Equatable {
    case itemUnavailable
}

struct ItemInformationReader: Sendable {
    func read(at url: URL) throws -> ItemInformation {
        guard url.isFileURL else { throw ItemInformationError.itemUnavailable }

        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0 else {
            throw ItemInformationError.itemUnavailable
        }

        let kind = info.st_mode & S_IFMT
        let path = url.standardizedFileURL.path
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let owner = attributes?[.ownerAccountName] as? String ?? String(info.st_uid)
        let group = attributes?[.groupOwnerAccountName] as? String ?? String(info.st_gid)
        if kind == S_IFLNK {
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path)
            return ItemInformation(
                name: url.lastPathComponent,
                path: path,
                kind: .symbolicLink,
                logicalSize: nil,
                creationDate: Date(timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec) + TimeInterval(info.st_birthtimespec.tv_nsec) / 1_000_000_000),
                modificationDate: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000),
                symbolicLinkTarget: target, owner: owner, group: group, mode: UInt16(info.st_mode & 0o7777)
            )
        }

        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
        } catch {
            values = URLResourceValues()
        }
        let itemKind: ItemInformation.Kind
        if kind == S_IFDIR {
            itemKind = .folder
        } else if kind == S_IFREG {
            itemKind = .file
        } else {
            itemKind = .other
        }
        let logicalSize = itemKind == .file ? values.fileSize.map(Int64.init) : nil
        return ItemInformation(
            name: url.lastPathComponent,
            path: path,
            kind: itemKind,
            logicalSize: logicalSize,
            creationDate: values.creationDate,
            modificationDate: values.contentModificationDate,
            symbolicLinkTarget: nil,
            tags: try? FinderTagService().read(at: url), owner: owner, group: group, mode: UInt16(info.st_mode & 0o7777)
        )
    }
}

struct PanelSelectionSummary: Equatable {
    let visibleCount: Int
    let hiddenCount: Int
    let folderCount: Int
    let unavailableCount: Int
    let knownFileCount: Int
    let knownFileBytes: Int64
    let sizeOverflowed: Bool

    /// Single metadata-only pass; synthetic parent rows never appear in entries.
    static func summarize(entries: [FileEntry], selectedIDs: Set<String>, filter: String) -> Self {
        var visible = 0, folders = 0, unavailable = 0, files = 0
        var bytes: Int64 = 0
        var overflowed = false
        for entry in entries where selectedIDs.contains(entry.id) {
            guard QuickSearch.matches(query: filter, name: entry.name) else { continue }
            visible += 1
            switch entry.selectionSize {
            case .folder:
                folders += 1
            case .knownRegularFile(let size):
                files += 1
                let sum = bytes.addingReportingOverflow(size)
                overflowed = overflowed || sum.overflow
                bytes = sum.overflow ? .max : sum.partialValue
            case .unavailable:
                unavailable += 1
            }
        }
        return Self(visibleCount: visible, hiddenCount: max(0, selectedIDs.count - visible),
                    folderCount: folders, unavailableCount: unavailable, knownFileCount: files,
                    knownFileBytes: bytes, sizeOverflowed: overflowed)
    }

    /// The panel footer, which is also its accessibility label. Folders and items without a known
    /// size never read as a known 0 bytes (#274): a total is shown only when it covers every
    /// visible selected item or, labelled as the known size, at least one file.
    func text(totalCount: Int, showsHidden: Bool, locale: Locale = .current) -> String {
        var parts = [L10n.string("selectionSummary.count", locale: locale, visibleCount, totalCount)]
        let partial = folderCount > 0 || unavailableCount > 0
        if knownFileCount > 0 || !partial {
            let size = FileEntry.formattedSize(knownFileBytes, locale: locale)
            let total = sizeOverflowed ? "≥ " + size : size
            parts.append(L10n.string(partial ? "selectionSummary.knownSize" : "selectionSummary.bytes", locale: locale, total))
        }
        if folderCount > 0 { parts.append(L10n.string("selectionSummary.folders", locale: locale, folderCount)) }
        if unavailableCount > 0 { parts.append(L10n.string("selectionSummary.unknownSize", locale: locale, unavailableCount)) }
        if showsHidden { parts.append(L10n.string("selectionSummary.hidden", locale: locale, hiddenCount)) }
        return parts.joined(separator: " · ")
    }
}

enum ResolvedPathContainment {
    static func resolved(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    static func contains(_ candidate: URL, within root: URL) -> Bool {
        let rootPath = resolved(root).path
        let candidatePath = resolved(candidate).path
        if rootPath == "/" {
            return candidatePath.hasPrefix("/")
        }
        return candidatePath == rootPath || candidatePath.isPath(below: rootPath)
    }
}

enum FileSortKey: String, CaseIterable, Codable, Sendable {
    case name
    case kind
    case size
    case modified
    case created
    case permissions
    case fileExtension

    var needsExtendedMetadata: Bool { self == .created || self == .permissions }
}

struct FileSortOrder: Equatable, Sendable {
    var key: FileSortKey
    var ascending: Bool

    static let nameAscending = FileSortOrder(key: .name, ascending: true)
}

struct DirectoryReader: Sendable {
    var beforeRead: @Sendable (URL) -> Void = { _ in }

    private static func canonicalExistingURL(_ url: URL) throws -> URL {
        var failureCode: Int32 = 0
        let resolvedPath = url.path.withCString { path in
            let result = realpath(path, nil)
            if result == nil { failureCode = errno }
            return result
        }
        guard let resolvedPath else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failureCode))
        }
        defer { free(resolvedPath) }
        return URL(fileURLWithPath: String(cString: resolvedPath), isDirectory: true)
    }

    private static func isContained(_ candidate: URL, within root: URL) -> Bool {
        let rootPath = root.path
        let candidatePath = candidate.path
        if rootPath == "/" { return candidatePath.hasPrefix("/") }
        return candidatePath == rootPath || candidatePath.isPath(below: rootPath)
    }

    func read(
        _ url: URL,
        showHidden: Bool,
        sortOrder: FileSortOrder = .nameAscending,
        containmentRoot: URL? = nil,
        visibleHiddenItemPaths: Set<String> = [],
        includeExtendedMetadata: Bool = false
    ) throws -> [FileEntry] {
        let normalizedURL = url.standardizedFileURL
        beforeRead(normalizedURL)
        let canonicalRoot = try containmentRoot.map(Self.canonicalExistingURL)
        // Resolve the exact filesystem object before reading metadata. Foundation's
        // URL symlink resolver can leave system aliases such as /tmp unresolved in
        // an app process, so use realpath for the path used by metadata and listing.
        let directoryURL = try Self.canonicalExistingURL(normalizedURL)
        if let canonicalRoot,
           !Self.isContained(directoryURL, within: canonicalRoot) {
            throw SMBConnectionError.pathEscapesMount
        }
        let values = try directoryURL.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else {
            throw FileManagerError.notDirectory(url)
        }

        // Mounted SMB directories use the local enumerator, but the local-files preference must
        // never change what a remote listing exposes.
        let explicitlyVisibleHiddenPaths = Set(visibleHiddenItemPaths.map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        })
        let shouldEnumerateHidden = (showHidden && containmentRoot == nil) || !explicitlyVisibleHiddenPaths.isEmpty
        let options: FileManager.DirectoryEnumerationOptions = shouldEnumerateHidden ? [] : [.skipsHiddenFiles]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey],
            options: options
        )
        var kindsByExtension: [String: String] = [:]
        let entries: [FileEntry] = urls.compactMap { childURL -> FileEntry? in
            if let canonicalRoot {
                guard let canonicalChild = try? Self.canonicalExistingURL(childURL),
                      Self.isContained(canonicalChild, within: canonicalRoot) else {
                    return nil
                }
            }
            let displayedURL = normalizedURL.path == directoryURL.path
                ? childURL
                : normalizedURL.appendingPathComponent(childURL.lastPathComponent)
            let ext = displayedURL.pathExtension.lowercased()
            if !ext.isEmpty && kindsByExtension[ext] == nil {
                kindsByExtension[ext] = FileEntry.kind(forExtension: ext)
            }
            guard let entry = try? FileEntry(url: displayedURL, displayKind: kindsByExtension[ext],
                                           includeExtendedMetadata: includeExtendedMetadata) else { return nil }
            if !showHidden || containmentRoot != nil {
                let isHidden = entry.isHidden || entry.name.hasPrefix(".")
                guard !isHidden || explicitlyVisibleHiddenPaths.contains(entry.id) else { return nil }
            }
            return entry
        }
        return FileEntrySorting.sorted(entries, by: sortOrder)
    }

    func parent(of url: URL) -> URL {
        let normalized = url.standardizedFileURL
        return normalized.path == normalized.pathComponents.first.map({ "/\($0)" })
            ? normalized
            : normalized.deletingLastPathComponent()
    }
}

enum FileEntrySorting {
    /// `folderSizes` holds calculated folder sizes by entry ID (#206). By size, a folder without
    /// one keeps its listed size (0 for a local folder, the server's value on FTP/SFTP), so the
    /// order is unchanged until sizes are calculated; folders still come before files.
    static func sorted(_ entries: [FileEntry], by sortOrder: FileSortOrder,
                       folderSizes: [String: UInt64] = [:]) -> [FileEntry] {
        func sizeKey(_ entry: FileEntry) -> Int64 {
            guard entry.isDirectory, let calculated = folderSizes[entry.id] else { return entry.size }
            return Int64(clamping: calculated)
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            let comparison: ComparisonResult
            switch sortOrder.key {
            case .name:
                comparison = $0.name.localizedStandardCompare($1.name)
            case .kind:
                comparison = $0.displayKind.localizedStandardCompare($1.displayKind)
            case .size:
                let left = sizeKey($0), right = sizeKey($1)
                comparison = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
            case .fileExtension:
                comparison = $0.fileExtension.localizedStandardCompare($1.fileExtension)
            case .permissions:
                comparison = compareOptional($0.permissions, $1.permissions)
            case .created, .modified:
                switch (sortOrder.key == .created ? $0.created : $0.modified,
                        sortOrder.key == .created ? $1.created : $1.modified) {
                case let (left?, right?) where left != right:
                    comparison = left < right ? .orderedAscending : .orderedDescending
                case (nil, nil):
                    comparison = .orderedSame
                case (nil, _?):
                    comparison = .orderedAscending
                case (_?, nil):
                    comparison = .orderedDescending
                default:
                    comparison = .orderedSame
                }
            }

            if comparison == .orderedSame {
                let fallback = $0.name.localizedStandardCompare($1.name)
                return fallback == .orderedSame
                    ? false
                    : fallback == (sortOrder.ascending ? .orderedAscending : .orderedDescending)
            }
            return comparison == (sortOrder.ascending ? .orderedAscending : .orderedDescending)
        }
    }

    private static func compareOptional<T: Comparable>(_ left: T?, _ right: T?) -> ComparisonResult {
        switch (left, right) {
        case let (left?, right?): left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        case (nil, nil): .orderedSame
        case (nil, _?): .orderedAscending
        case (_?, nil): .orderedDescending
        }
    }
}

enum FileManagerError: LocalizedError {
    case notDirectory(URL)
    case sourceMissing(URL)
    case destinationExists(URL)
    /// The code does not tell which side failed. Otherwise use `readFailed` or `writeFailed`.
    case copyFailed(URL, Int32)
    case readFailed(URL, Int32)
    case writeFailed(URL, Int32)
    case moveFailed(URL, Int32)
    /// A check could not be done. That is not a finding of the check.
    case checkFailed(URL, Int32)
    case unsupportedItem(URL)
    /// This item is missing from a copy that finished without an error.
    case copyIncomplete(URL)
    case unsafeDestination(URL)
    case invalidName
    case noSelection
    case undoUnavailable
    case itemChangedSinceOperation(URL)
    case copySourceChanged(URL)
    case rollbackFailed(URL)
    /// Like `rollbackFailed`, but the new item is verified to be gone.
    case rollbackItemMissing(URL)
    /// Removing sources after copying to another volume stopped after at least one removal or uncertain result.
    case partialMoveRemoval(item: URL, reason: String, removed: String, partial: String, untouched: String)

    var errorDescription: String? { message() }

    func message(locale: Locale = .current) -> String {
        func reason(_ code: Int32) -> String { Self.reason(code, locale: locale) }
        return switch self {
        case .notDirectory(let url): L10n.string("file.error.notDirectory", locale: locale, url.path)
        case .sourceMissing(let url): L10n.string("file.error.sourceMissing", locale: locale, url.path)
        case .destinationExists(let url):
            L10n.string("file.error.destinationExists", locale: locale, url.lastPathComponent)
        case .copyFailed(let url, let code):
            L10n.string("file.error.copyFailed", locale: locale, url.path, reason(code))
        case .readFailed(let url, let code):
            L10n.string("file.error.readFailed", locale: locale, url.path, reason(code))
        case .writeFailed(let url, let code):
            L10n.string("file.error.writeFailed", locale: locale, url.path, reason(code))
        case .moveFailed(let url, let code):
            L10n.string("file.error.moveFailed", locale: locale, url.path, reason(code))
        case .checkFailed(let url, let code):
            L10n.string("file.error.checkFailed", locale: locale, url.path, reason(code))
        case .unsupportedItem(let url): L10n.string("file.error.unsupportedItem", locale: locale, url.path)
        case .copyIncomplete(let url): L10n.string("file.error.copyIncomplete", locale: locale, url.path)
        case .unsafeDestination(let url): L10n.string("file.error.unsafeDestination", locale: locale, url.path)
        case .invalidName: L10n.string("file.error.invalidName", locale: locale)
        case .noSelection: L10n.string("file.error.noSelection", locale: locale)
        case .undoUnavailable: L10n.string("file.error.undoUnavailable", locale: locale)
        case .copySourceChanged(let url):
            L10n.string("file.error.copySourceChanged", locale: locale, url.lastPathComponent)
        case .itemChangedSinceOperation(let url):
            L10n.string("file.error.changedSinceOperation", locale: locale, url.lastPathComponent)
        case .rollbackFailed(let url):
            L10n.string("file.error.rollback", locale: locale, url.path)
        case .rollbackItemMissing(let url):
            L10n.string("file.error.rollbackItemMissing", locale: locale, url.path)
        case .partialMoveRemoval(let item, let reason, let removed, let partial, let untouched):
            L10n.string("file.error.partialMoveRemoval", locale: locale, item.path, reason, removed, partial, untouched)
        }
    }
}

extension FileManagerError {
    /// A clear reason followed by the system text, which is always in English.
    static func reason(_ code: Int32, locale: Locale = .current) -> String {
        let key = switch code {
        case EACCES: "permission"
        case EPERM: "notPermitted"
        case EROFS: "readOnly"
        case ENOSPC, EDQUOT: "noSpace"
        case EFBIG: "tooLarge"
        case EIO, ENXIO, ENODEV: "disk"
        case ENOTSUP, EOPNOTSUPP: "unsupported"
        case ENOENT: "missing"
        case EEXIST: "exists"
        case ELOOP: "link"
        default: "other"
        }
        return L10n.string("file.error.reason.\(key)", locale: locale) + " (\(String(cString: strerror(code))))"
    }

    /// Why a folder could not be opened. Foundation describes a system error only in general
    /// terms, so describe its code like the other file errors. Errors of the app keep their message.
    static func navigationMessage(for error: Error, at url: URL, locale: Locale = .current) -> String {
        let domain = (error as NSError).domain
        guard domain == NSPOSIXErrorDomain || domain == NSCocoaErrorDomain,
              let code = posixCode(of: error) else { return error.localizedDescription }
        if code == ENOTDIR { return Self.notDirectory(url).message(locale: locale) }
        return L10n.string("navigation.error.openFailed", locale: locale, url.path, reason(code, locale: locale))
    }

    /// These codes mean that a path no longer leads to the expected item.
    static func isFinding(_ code: Int32) -> Bool { code == ENOENT || code == ENOTDIR || code == ELOOP }

    /// What a check that got `code` should report: its finding, or why it could not be done.
    static func failedCheck(_ code: Int32, at url: URL, _ finding: Error) -> Error {
        isFinding(code) ? finding : checkFailed(url, code)
    }

    /// Copying the content reads one side and writes the other, but these codes come only from writing.
    static func copying(_ source: URL, to destination: URL, _ code: Int32) -> Self {
        switch code {
        case ENOSPC, EDQUOT, EROFS, EFBIG: .writeFailed(destination, code)
        default: .copyFailed(source, code)
        }
    }

    /// The code behind a Foundation error.
    static func posixCode(of error: Error) -> Int32? {
        var current: NSError? = error as NSError
        for _ in 0..<8 {
            guard let checked = current else { break }
            if checked.domain == NSPOSIXErrorDomain { return Int32(exactly: checked.code) }
            current = checked.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let error = error as NSError
        let isMissing = error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
        return isMissing ? ENOENT : nil
    }

    /// The same failure, but at the place that `newURL` returns. It never changes the path of an
    /// original or a backup, and it leaves findings alone.
    func reported(at newURL: (URL) -> URL?) -> Self {
        switch self {
        case .copyFailed(let url, let code): newURL(url).map { .copyFailed($0, code) } ?? self
        case .readFailed(let url, let code): newURL(url).map { .readFailed($0, code) } ?? self
        case .writeFailed(let url, let code): newURL(url).map { .writeFailed($0, code) } ?? self
        case .checkFailed(let url, let code): newURL(url).map { .checkFailed($0, code) } ?? self
        case .copyIncomplete(let url): newURL(url).map { .copyIncomplete($0) } ?? self
        default: self
        }
    }
}

extension URL {
    /// Unlike `URL(fileURLWithPath:)`, this keeps the exact bytes of the path.
    init(exactPath path: String) {
        self = path.withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil)
        }
    }

    /// `hidden` is an item in a hidden folder with a unique name. For that item, anything inside it or
    /// its folder, this returns the matching place at `item`. It compares only the unique name, because
    /// the rest of the path can be spelled differently (`/var` and `/private/var`).
    func moved(from hidden: URL, to item: URL) -> URL? {
        let folder = Array(hidden.deletingLastPathComponent().lastPathComponent.utf8)
        let names = path.utf8.split(separator: UInt8(ascii: "/"))
        guard let index = names.lastIndex(where: { $0.elementsEqual(folder) }) else { return nil }
        return URL(exactPath: names.dropFirst(index + 2).reduce(item.path) { $0 + "/" + String(decoding: $1, as: UTF8.self) })
    }
}

/// Native object identity follows renames on one volume and rejects observed replacements.
/// These are preflight checks, not atomic locks against another process changing a path.
struct FileObjectIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let kind: mode_t
    let birthSeconds: Int64
    let birthNanoseconds: Int64

    static func capture(at url: URL) throws -> Self {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Self(info)
    }

    func matches(at url: URL) -> Bool { (try? Self.capture(at: url)) == self }

    /// Throws `finding` if the item is missing, or the cause if it cannot be checked.
    static func capture(at url: URL, orThrow finding: Error) throws -> Self {
        do { return try capture(at: url) } catch {
            guard let code = FileManagerError.posixCode(of: error) else { throw error }
            throw FileManagerError.failedCheck(code, at: url, finding)
        }
    }

    /// The same check as `matches`. Throws `finding` if another item is there or none is, or the cause
    /// if it cannot be checked.
    func require(at url: URL, orThrow finding: Error) throws {
        guard try Self.capture(at: url, orThrow: finding) == self else { throw finding }
    }

    func withInode(of other: Self) -> Self {
        Self(device: device, inode: other.inode, kind: kind, birthSeconds: birthSeconds, birthNanoseconds: birthNanoseconds)
    }
}

extension FileObjectIdentity {
    init(_ info: stat) {
        self.init(device: info.st_dev, inode: info.st_ino, kind: info.st_mode & S_IFMT,
                  birthSeconds: Int64(info.st_birthtimespec.tv_sec),
                  birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec))
    }
}

/// What a path holds. A link is never followed, so a broken link occupies its name too.
enum PathOccupancy: Equatable {
    case occupied, free
    /// For example, a folder on the path cannot be searched. An operation needs an occupied
    /// source and a free destination, so it never continues with this one.
    case unknown(Int32)

    static func check(_ url: URL) -> Self {
        var info = stat()
        let code = url.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
        switch code {
        case 0: return .occupied
        // No item can have a name that is too long. The operation itself reports such a name.
        case ENOENT, ENAMETOOLONG: return .free
        default: return .unknown(code)
        }
    }

    static func requireOccupied(_ url: URL) throws {
        try check(url).require(.occupied, at: url, orThrow: FileManagerError.sourceMissing(url))
    }

    static func requireFree(_ url: URL) throws {
        try check(url).require(.free, at: url, orThrow: FileManagerError.destinationExists(url))
    }

    private func require(_ expected: Self, at url: URL, orThrow finding: Error) throws {
        if case .unknown(let code) = self { throw FileManagerError.failedCheck(code, at: url, finding) }
        guard self == expected else { throw finding }
    }
}

/// Reservations cover both ancestors and descendants, using path components rather
/// than string prefixes. Capture aliases before starting a worker so navigation or
/// a symlink spelling cannot bypass an in-flight operation's reservation.
struct FileMutationFootprint {
    private struct Root {
        let url: URL
        let aliases: [[String]]
        let identity: FileObjectIdentity?
    }

    private let roots: [Root]

    init(_ urls: [URL]) {
        roots = urls.map { url in
            let original = url.standardizedFileURL
            // Foundation may leave parent symlinks unresolved when the leaf does
            // not exist yet (exactly the case for New Folder/New File).
            var existing = original
            var missing: [String] = []
            while (try? FileObjectIdentity.capture(at: existing)) == nil, existing.path != "/" {
                missing.insert(existing.lastPathComponent, at: 0)
                existing.deleteLastPathComponent()
            }
            let resolved = missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
            // Case folding is deliberately conservative, including unavailable volumes.
            let aliases = [original, resolved].map {
                $0.pathComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
            }
            return Root(url: original, aliases: aliases,
                        identity: try? FileObjectIdentity.capture(at: resolved))
        }
    }

    func firstConflict(with other: Self) -> URL? {
        for root in roots {
            for candidate in other.roots {
                if let identity = root.identity, identity == candidate.identity { return root.url }
                for path in root.aliases {
                    for otherPath in candidate.aliases {
                        if path.starts(with: otherPath) || otherPath.starts(with: path) { return root.url }
                    }
                }
            }
        }
        return nil
    }
}

struct FileMutationConflict: LocalizedError {
    let path: URL?

    var errorDescription: String? {
        if let path { return L10n.string("mutation.conflict", path.path) }
        return L10n.string("mutation.wait")
    }
}

/// A conservative description of a file tree used before an undo removes or
/// moves anything. It intentionally includes descendants so that adding a
/// file to a copied or newly-created directory blocks the undo.
struct FileTreeSnapshot: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let relativePath: String
        var identity: FileObjectIdentity
        let isDirectory: Bool
        let isSymbolicLink: Bool
        let fileSize: Int64
        let modificationDate: Date?
        let creationDate: Date?
    }

    private let entries: [Entry]

    var entryCount: Int { entries.count }

    private var root: Entry? { entries.first { $0.relativePath == "." } }
    var rootIdentity: FileObjectIdentity? { root?.identity }
    /// Zero for a folder.
    var rootFileSize: Int64 { root?.fileSize ?? 0 }

    /// The current snapshot of a single item, but only if nothing except its inode differs.
    /// The caller must prove that it is the same item.
    func withNewRootInode(at url: URL) -> FileTreeSnapshot? {
        guard let current = try? Self.capture(at: url), let identity = current.rootIdentity,
              entries.count == 1, var expected = root else { return nil }
        expected.identity = expected.identity.withInode(of: identity)
        return current.entries == [expected] ? current : nil
    }

    static func capture(at url: URL, fileManager: FileManager = .default,
                        onEntry: (() throws -> Void)? = nil) throws -> FileTreeSnapshot {
        var captured: [Entry] = []
        try read(url, fileManager: fileManager, onEntry: onEntry, into: &captured)
        return FileTreeSnapshot(entries: captured.sorted { $0.relativePath < $1.relativePath })
    }

    /// After an error, `captured` holds what was read before it.
    private static func read(_ url: URL, fileManager: FileManager, onEntry: (() throws -> Void)?,
                             into captured: inout [Entry]) throws {
        // Directory enumeration canonicalizes parent aliases such as /var → /private/var.
        // Canonicalize the parent too, while preserving the root item if it is a symlink.
        let (parentPath, parentError) = url.deletingLastPathComponent().path.withCString {
            let resolved = realpath($0, nil)
            return (resolved, resolved == nil ? errno : 0)
        }
        guard let parentPath else {
            throw FileManagerError.failedCheck(parentError, at: url, FileManagerError.sourceMissing(url))
        }
        defer { free(parentPath) }
        let root = URL(fileURLWithPath: String(cString: parentPath), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        try PathOccupancy.requireOccupied(root)

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ]

        func append(_ item: URL, relativePath: String) throws {
            try onEntry?()
            let values: URLResourceValues
            do { values = try item.resourceValues(forKeys: keys) } catch {
                guard let code = FileManagerError.posixCode(of: error) else { throw error }
                throw FileManagerError.failedCheck(code, at: item, FileManagerError.sourceMissing(item))
            }
            captured.append(Entry(
                relativePath: relativePath,
                identity: try FileObjectIdentity.capture(at: item, orThrow: FileManagerError.sourceMissing(item)),
                isDirectory: values.isDirectory == true,
                isSymbolicLink: values.isSymbolicLink == true,
                fileSize: Int64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate,
                creationDate: values.creationDate
            ))
        }

        try append(root, relativePath: ".")
        // Undo may remove the complete tree, including application/document packages.
        // Every descendant must participate; incomplete enumeration cannot authorize undo.
        if captured.first?.isDirectory == true && captured.first?.isSymbolicLink == false {
            var enumerationError: Error?
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: { item, error in
                    enumerationError = FileManagerError.posixCode(of: error).map {
                        FileManagerError.isFinding($0) ? FileManagerError.sourceMissing(item)
                            : FileManagerError.readFailed(item, $0)
                    } ?? error
                    return false
                }
            ) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: root.path])
            }
            for case let item as URL in enumerator {
                guard let relativePath = item.path.pathBelow(root.path) else { throw FileManagerError.unsafeDestination(item) }
                try append(item, relativePath: relativePath)
            }
            if let enumerationError { throw enumerationError }
        }
    }

    func matchesCurrent(at url: URL, fileManager: FileManager = .default) -> Bool {
        guard let current = try? Self.capture(at: url, fileManager: fileManager) else { return false }
        return self == current
    }

    func verifyCurrent(at url: URL, fileManager: FileManager, onEntry: @escaping () throws -> Void) throws {
        try requireCurrent(at: url, fileManager: fileManager, onEntry: onEntry)
    }

    /// The same check as `matchesCurrent`. If reading stops early, the part that was read still shows
    /// whether the item changed. Otherwise the cause of the failure is thrown, not a change.
    /// `item` is the name the user knows, if `url` is in a hidden folder.
    func requireCurrent(at url: URL, reportedAs item: URL? = nil, fileManager: FileManager = .default,
                        onEntry: (() throws -> Void)? = nil) throws {
        let changed = FileManagerError.itemChangedSinceOperation(item ?? url)
        var current: [Entry] = []
        do {
            try Self.read(url, fileManager: fileManager, onEntry: onEntry, into: &current)
        } catch let error as CancellationError {
            throw error
        } catch {
            // Keys that differ only in their Unicode form are equal.
            let expected = Dictionary(grouping: entries, by: \.relativePath)
            guard current.allSatisfy({ expected[$0.relativePath]?.contains($0) == true }) else { throw changed }
            switch error as? FileManagerError {
            case .sourceMissing, .unsafeDestination: throw changed
            case let failure?: throw failure.reported { found in item.flatMap { found.moved(from: url, to: $0) } }
            case nil: throw error
            }
        }
        guard current.sorted(by: { $0.relativePath < $1.relativePath }) == entries else { throw changed }
    }
}
