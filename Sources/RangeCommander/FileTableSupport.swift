import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum FileTableSelection {
    static func rowsForSelectingAllEntries(entryCount: Int, showsParentRow: Bool) -> IndexSet {
        let firstEntryRow = showsParentRow ? 1 : 0
        return IndexSet(integersIn: firstEntryRow..<(firstEntryRow + entryCount))
    }

    static func entryIDs(for rows: IndexSet, entries: [FileEntry], showsParentRow: Bool) -> Set<String> {
        Set(rows.compactMap { row in
            let entryIndex = row - (showsParentRow ? 1 : 0)
            guard entries.indices.contains(entryIndex) else { return nil }
            return entries[entryIndex].id
        })
    }
}

enum FileExportCapability: Equatable, Sendable {
    case localFilesystem
    case mountedSMB
    case unavailable

    static func resolve(isRemoteReadOnly: Bool, isMountedSMB: Bool, isBrowsingArchive: Bool) -> Self {
        guard !isBrowsingArchive else { return .unavailable }
        if !isRemoteReadOnly { return .localFilesystem }
        return isMountedSMB ? .mountedSMB : .unavailable
    }

    func fileURL(for entry: FileEntry) -> URL? {
        guard self != .unavailable, entry.url.isFileURL else { return nil }
        return entry.url
    }
}

enum FileContextMenuEligibility {
    static func informationURL(for entries: [FileEntry], capability: FileExportCapability) -> URL? {
        guard entries.count == 1, let entry = entries.first else { return nil }
        return capability.fileURL(for: entry)
    }

    static func filesystemURLs(for entries: [FileEntry], capability: FileExportCapability) -> [URL] {
        guard capability != .unavailable else { return [] }
        return entries.compactMap { entry in
            guard let url = capability.fileURL(for: entry),
                  FileManager.default.isReadableFile(atPath: url.path) else { return nil }
            return url
        }
    }

    static func openWithURL(for entries: [FileEntry], capability: FileExportCapability) -> URL? {
        guard entries.count == 1, let entry = entries.first,
              case .knownRegularFile = entry.selectionSize,
              let url = filesystemURLs(for: entries, capability: capability).first else { return nil }
        return url
    }

    /// The archives that the whole-archive extraction commands accept (#196): every entry is a local
    /// file whose name `ArchiveIndex.isBrowsableExtension` enters, so ZIP-based documents (#180) are
    /// not. Empty when any entry is not, or in a remote panel or inside an archive.
    static func extractableArchiveURLs(for entries: [FileEntry], isRemoteReadOnly: Bool, isBrowsingArchive: Bool) -> [URL] {
        guard !isRemoteReadOnly, !isBrowsingArchive, !entries.isEmpty,
              entries.allSatisfy({ !$0.isDirectory && $0.url.isFileURL && ArchiveIndex.isBrowsableExtension($0.url) }) else {
            return []
        }
        return entries.map(\.url)
    }
}

enum FileContextMenuEventRouting {
    /// `nil` means the hit row is already selected, so a context click should
    /// preserve the full multi-selection. A negative row is handled by the
    /// clip view as a blank-area click.
    static func rowsToSelect(onRightClick row: Int, selectedRows: IndexSet) -> IndexSet? {
        guard row >= 0, !selectedRows.contains(row) else { return nil }
        return IndexSet(integer: row)
    }

    static func clearsSelectionOnRightClick(tableRow: Int) -> Bool {
        tableRow < 0
    }
}

struct FileColumnLayout: Codable, Equatable {
    struct Item: Codable, Equatable {
        var column: FileSortKey
        var width: Double
        var hidden: Bool
    }

    var items: [Item]
    /// True after the user makes Name narrower than the available space.
    /// Optional, so layouts saved before this option keep filling the pane.
    var keepsNameWidth: Bool?
    static let storageKey = "fileColumnLayouts.v1"
    static let standard = FileColumnLayout(items: FileSortKey.allCases.map {
        Item(column: $0, width: defaultWidth($0), hidden: $0.needsExtendedMetadata || $0 == .fileExtension)
    })

    var needsExtendedMetadata: Bool { items.contains { !$0.hidden && $0.column.needsExtendedMetadata } }

    static func defaultWidth(_ column: FileSortKey) -> Double {
        switch column {
        case .name: 190
        case .kind: 145
        case .size: 86
        case .modified, .created: automaticDateWidth
        case .permissions: 90
        case .fileExtension: 80
        }
    }

    /// The former fixed width of the date columns. Every saved layout contains it unless the
    /// user dragged that column, so a date column stored at this width is shown as wide as the
    /// full date and time need in the current format (#238).
    static let automaticDateWidth: Double = 126

    /// The narrowest width a column is dragged or squeezed to. A date column's real minimum is
    /// measured from its date-only text and header; this one applies only until it is measured.
    static func minimumWidth(_ column: FileSortKey) -> Double {
        switch column {
        case .name: 140
        case .kind: 68
        case .size: 72
        case .modified, .created: 80
        case .permissions: 85
        case .fileExtension: 70
        }
    }

    func normalized() -> FileColumnLayout {
        var seen: Set<FileSortKey> = []
        var result = items.filter { seen.insert($0.column).inserted }.map { item in
            Item(column: item.column,
                 width: item.width.isFinite ? max(40, min(4000, item.width)) : Self.defaultWidth(item.column),
                 hidden: item.column == .name ? false : item.hidden)
        }
        result += Self.standard.items.filter { !seen.contains($0.column) }
        return FileColumnLayout(items: result, keepsNameWidth: keepsNameWidth)
    }

    private static let cache = FileColumnLayoutCache()

    static var cacheDecodeCount: Int { cache.currentDecodeCount() }

    static func load(for side: PanelID, defaults: UserDefaults = .standard) -> FileColumnLayout {
        cache.load(for: side, defaults: defaults)
    }

    func save(for side: PanelID, defaults: UserDefaults = .standard) {
        Self.cache.save(self, for: side, defaults: defaults)
    }
}

/// The text of a date column: the full date and time, or the date alone when the column is
/// too narrow for both (#238), so that a date is never cut off.
enum FileDateColumnStyle: Equatable {
    case full
    case dateOnly

    func text(for date: Date?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let date else { return "—" }
        return switch self {
        case .full: date.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: locale))
        case .dateOnly: date.formatted(Date.FormatStyle(date: .numeric, time: .omitted, locale: locale))
        }
    }

    /// The width of the widest text this style gives, as `measure` sees it. Digits of the
    /// system font differ in width, so each part of the date takes its widest value in turn.
    func widestTextWidth(locale: Locale = .autoupdatingCurrent, measure: (String) -> Double) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        var parts = DateComponents(year: 2028, month: 12, day: 28, hour: 20, minute: 8)
        var candidates: [(WritableKeyPath<DateComponents, Int?>, [Int])] = [
            (\.year, [2000, 2008, 2020, 2028, 2080, 2088]),
            (\.month, [10, 11, 12]),
            (\.day, [10, 20, 28, 30])
        ]
        if self == .full {
            candidates += [(\.hour, [0, 10, 12, 20, 22, 23]), (\.minute, [0, 8, 28, 48, 58])]
        }
        var widest = 0.0
        for (part, values) in candidates {
            var widestValue = parts[keyPath: part]
            for value in values {
                var trial = parts
                trial[keyPath: part] = value
                guard let date = calendar.date(from: trial) else { continue }
                let width = measure(text(for: date, locale: locale))
                if width > widest {
                    widest = width
                    widestValue = value
                }
            }
            parts[keyPath: part] = widestValue
        }
        return widest
    }
}

/// How the visible columns of a file table share the pane (#238). Display only: the result is
/// never saved, and the saved widths come back as soon as there is room for them.
struct FileColumnFit: Equatable {
    struct Column: Equatable {
        var key: FileSortKey
        /// The saved width.
        var preferred: Double
        var minimum: Double
        /// For a date column, the width of its full date and time; `minimum` fits the date alone.
        var fullDateWidth: Double?
    }

    var widths: [FileSortKey: Double]
    /// Date columns narrower than their full date and time, which show the date alone.
    var dateOnlyColumns: Set<FileSortKey>

    private static let tolerance = 0.5

    /// The width a column takes when there is room: its saved width, or the full date and time
    /// for a date column at the automatic width. `fixed` is a column the user is dragging.
    static func desiredWidth(of column: Column, fixed: FileSortKey? = nil) -> Double {
        if let full = column.fullDateWidth, column.key != fixed,
           abs(column.preferred - FileColumnLayout.automaticDateWidth) < tolerance {
            return full
        }
        return max(column.preferred, column.minimum)
    }

    /// When the columns do not fit, Kind gives up width first, then Name down to its minimum,
    /// then the date columns switch to the date alone, then the other columns shrink to their
    /// minimums. Whatever still does not fit scrolls. Spare width goes to Name unless the user
    /// narrowed it. `fixed`, the column the user is dragging, keeps its width.
    static func resolve(
        columns: [Column],
        available: Double,
        keepsNameWidth: Bool,
        fixed: FileSortKey? = nil
    ) -> FileColumnFit {
        let desired = Dictionary(columns.map { ($0.key, desiredWidth(of: $0, fixed: fixed)) }) { first, _ in first }
        var widths = desired
        var excess = widths.values.reduce(0, +) - available

        func shrink(_ column: Column, to floor: Double) {
            guard excess > 0, column.key != fixed, let width = widths[column.key] else { return }
            let cut = min(excess, max(0, width - floor))
            widths[column.key] = width - cut
            excess -= cut
        }
        func restore(_ key: FileSortKey) {
            guard excess < 0, key != fixed, let width = widths[key], let target = desired[key] else { return }
            let added = min(-excess, max(0, target - width))
            widths[key] = width + added
            excess += added
        }

        let kind = columns.first { $0.key == .kind }
        let name = columns.first { $0.key == .name }
        let dates = columns.filter { $0.fullDateWidth != nil }
        if excess > 0 {
            if let kind { shrink(kind, to: kind.minimum) }
            if let name { shrink(name, to: name.minimum) }
            for date in dates { shrink(date, to: date.fullDateWidth ?? date.minimum) }
            if excess > 0 {
                // All date columns switch together, so the panel shows one date format.
                for date in dates where date.key != fixed {
                    guard let width = widths[date.key], let full = date.fullDateWidth,
                          width >= full - tolerance else { continue }
                    widths[date.key] = date.minimum
                    excess -= width - date.minimum
                }
                // The switch frees a whole time's width: give back what is not needed.
                restore(.name)
                restore(.kind)
            }
            for column in columns where column.key != .kind && column.key != .name {
                shrink(column, to: column.minimum)
            }
        } else if excess < 0, !keepsNameWidth, fixed != .name, let width = widths[.name] {
            widths[.name] = width - excess
        }
        let dateOnly = dates.filter { date in
            guard let width = widths[date.key], let full = date.fullDateWidth else { return false }
            return width < full - tolerance
        }
        return FileColumnFit(widths: widths, dateOnlyColumns: Set(dateOnly.map(\.key)))
    }
}

private final class FileColumnLayoutCacheBox {
    var rawData: Data?
    var layouts: [String: FileColumnLayout]

    init(rawData: Data?, layouts: [String: FileColumnLayout]) {
        self.rawData = rawData
        self.layouts = layouts
    }
}

private final class FileColumnLayoutCache: @unchecked Sendable {
    private let lock = NSLock()
    private let entries = NSMapTable<UserDefaults, FileColumnLayoutCacheBox>.weakToStrongObjects()
    private var decodeCount = 0

    func load(for side: PanelID, defaults: UserDefaults) -> FileColumnLayout {
        let sideKey = side == .left ? "left" : "right"
        let rawData = defaults.data(forKey: FileColumnLayout.storageKey)
        lock.lock()
        defer { lock.unlock() }
        if let cached = entries.object(forKey: defaults), cached.rawData == rawData {
            return cached.layouts[sideKey] ?? .standard
        }
        let layouts = decodeNormalized(from: rawData)
        entries.setObject(FileColumnLayoutCacheBox(rawData: rawData, layouts: layouts), forKey: defaults)
        return layouts[sideKey] ?? .standard
    }

    func save(_ layout: FileColumnLayout, for side: PanelID, defaults: UserDefaults) {
        let sideKey = side == .left ? "left" : "right"
        let normalizedLayout = layout.normalized()
        let currentData = defaults.data(forKey: FileColumnLayout.storageKey)
        lock.lock()
        var layouts: [String: FileColumnLayout]
        if let cached = entries.object(forKey: defaults), cached.rawData == currentData {
            layouts = cached.layouts
        } else {
            layouts = decodeNormalized(from: currentData)
        }
        layouts[sideKey] = normalizedLayout
        let encoded = try? JSONEncoder().encode(layouts)
        if let encoded {
            entries.setObject(FileColumnLayoutCacheBox(rawData: encoded, layouts: layouts), forKey: defaults)
        }
        lock.unlock()
        if let encoded {
            defaults.set(encoded, forKey: FileColumnLayout.storageKey)
        }
    }

    func currentDecodeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return decodeCount
    }

    private func decodeNormalized(from data: Data?) -> [String: FileColumnLayout] {
        guard let data, !data.isEmpty else { return [:] }
        decodeCount += 1
        guard let decoded = try? JSONDecoder().decode([String: FileColumnLayout].self, from: data) else {
            return [:]
        }
        return decoded.mapValues { $0.normalized() }
    }
}

private struct SendableImageBox: @unchecked Sendable {
    let image: NSImage
}

@MainActor
final class FileIconCache {
    static let shared = FileIconCache()

    private let typeIcons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()
    private let fileIcons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 512
        return cache
    }()
    private var pendingCallbacks: [String: [(NSImage) -> Void]] = [:]
    private let work: BoundedFileSystemWork
    private let loader: @Sendable (String) -> NSImage

    init(
        work: BoundedFileSystemWork = BoundedFileSystemWork(limit: 4),
        loader: @escaping @Sendable (String) -> NSImage = { path in
            NSWorkspace.shared.icon(forFile: path)
        }
    ) {
        self.work = work
        self.loader = loader
    }

    func typeIcon(isDirectory: Bool, pathExtension: String) -> NSImage {
        let ext = pathExtension.lowercased()
        let key: NSString
        if ext == "app" {
            key = "<app>"
        } else if isDirectory {
            key = "<folder>"
        } else {
            key = ext as NSString
        }
        if let cached = typeIcons.object(forKey: key) {
            return cached
        }
        let type: UTType
        if ext == "app" {
            type = .applicationBundle
        } else if isDirectory {
            type = .folder
        } else {
            type = UTType(filenameExtension: ext) ?? .data
        }
        let image = NSWorkspace.shared.icon(for: type)
        typeIcons.setObject(image, forKey: key)
        return image
    }

    func cachedFileIcon(forPath path: String) -> NSImage? {
        fileIcons.object(forKey: path as NSString)
    }

    func loadFileIcon(forPath path: String, onLoaded: @escaping @MainActor (NSImage) -> Void) {
        if let cached = fileIcons.object(forKey: path as NSString) {
            onLoaded(cached)
            return
        }
        if pendingCallbacks[path] != nil {
            pendingCallbacks[path]?.append(onLoaded)
            return
        }
        pendingCallbacks[path] = [onLoaded]
        let loader = self.loader
        let work = self.work
        Task(priority: .utility) { [weak self] in
            let box = try? await work.run(timeout: 2, key: path) {
                SendableImageBox(image: loader(path))
            }
            guard let self else { return }
            let callbacks = self.pendingCallbacks.removeValue(forKey: path) ?? []
            guard let image = box?.image else { return }
            self.fileIcons.setObject(image, forKey: path as NSString)
            for callback in callbacks {
                callback(image)
            }
        }
    }
}
