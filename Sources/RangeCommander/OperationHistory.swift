import Foundation
import Combine

enum TransferUndoOrigin {
    @TaskLocal static var current: UUID?
}

struct UndoItem {
    var originTransferID: UUID? = TransferUndoOrigin.current
    let description: String
    let paths: [URL]
    let total: Int
    let precise: Bool
    let retainedEntryCount: Int
    let action: (UndoProgress) throws -> Void
}

/// Owned by one undo worker. A failed item is deliberately left uncertain: an
/// underlying filesystem operation may have changed it before returning an error.
final class UndoProgress: @unchecked Sendable {
    let paths: [URL]
    private(set) var completed: [URL] = []
    private(set) var attempted: URL?
    private(set) var legacyStarted = false
    private var units = 0
    let total: Int
    let publish: @Sendable (Int, Int) -> Void

    init(paths: [URL], total: Int, publish: @escaping @Sendable (Int, Int) -> Void) {
        self.paths = paths
        self.total = max(total, 1)
        self.publish = publish
    }

    func advance() throws {
        try Task.checkCancellation()
        units += 1
        if units == 1 || units % 100 == 0 || units >= total {
            publish(min(units, total), total)
        }
    }

    func apply(_ path: URL, _ operation: () throws -> Void) throws {
        try begin(path)
        try operation()
        try finish(path)
    }

    func begin(_ path: URL) throws {
        try Task.checkCancellation()
        attempted = path
    }

    func clearAttempted() {
        attempted = nil
    }

    func beginLegacy() throws {
        try Task.checkCancellation()
        legacyStarted = true
    }

    func finish(_ path: URL) throws {
        completed.append(path)
        attempted = nil
        try advance()
    }
}

@MainActor
final class OperationHistory: ObservableObject {
    nonisolated static let defaultMaxItemCount = 50
    nonisolated static let defaultMaxRetainedEntryCount = 100_000

    let maxItemCount: Int
    let maxRetainedEntryCount: Int
    @Published private(set) var items: [UndoItem] = []

    init(maxItemCount: Int = defaultMaxItemCount,
         maxRetainedEntryCount: Int = defaultMaxRetainedEntryCount) {
        self.maxItemCount = max(1, maxItemCount)
        self.maxRetainedEntryCount = max(1, maxRetainedEntryCount)
    }

    var canUndo: Bool { !items.isEmpty }
    var nextDescription: String { items.first?.description ?? "" }
    var retainedEntryCount: Int { items.reduce(0) { $0 + $1.retainedEntryCount } }

    func record(_ description: String, paths: [URL] = [], retainedEntryCount: Int? = nil,
                action: @escaping () throws -> Void) {
        let cost = max(1, retainedEntryCount ?? paths.count)
        items.insert(UndoItem(description: description, paths: paths, total: 1, precise: false,
                              retainedEntryCount: cost, action: { progress in
            try progress.beginLegacy()
            try action()
        }), at: 0)
        enforceRetentionLimits()
    }

    func record(_ description: String, paths: [URL], total: Int, retainedEntryCount: Int? = nil,
                action: @escaping (UndoProgress) throws -> Void) {
        let cost = max(1, retainedEntryCount ?? max(paths.count, total))
        items.insert(UndoItem(description: description, paths: paths, total: total, precise: true,
                              retainedEntryCount: cost, action: action), at: 0)
        enforceRetentionLimits()
    }

    func canUndo(originTransferID: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.originTransferID == originTransferID }) else {
            return false
        }
        guard !items[index].paths.isEmpty else { return index == 0 }
        let targetFootprint = FileMutationFootprint(items[index].paths)
        for newer in items[..<index] {
            guard !newer.paths.isEmpty else { continue }
            if FileMutationFootprint(newer.paths).firstConflict(with: targetFootprint) != nil {
                return false
            }
        }
        return true
    }

    func undo() throws {
        guard !items.isEmpty else { throw FileManagerError.undoUnavailable }
        let item = items.removeFirst()
        do {
            try item.action(UndoProgress(paths: [], total: 1, publish: { _, _ in }))
        } catch {
            items.insert(item, at: 0)
            enforceRetentionLimits()
            throw error
        }
    }

    func takeUndo() throws -> UndoItem {
        guard !items.isEmpty else { throw FileManagerError.undoUnavailable }
        return items.removeFirst()
    }

    func takeUndo(originTransferID: UUID) throws -> (item: UndoItem, index: Int) {
        guard canUndo(originTransferID: originTransferID),
              let index = items.firstIndex(where: { $0.originTransferID == originTransferID }) else {
            throw FileManagerError.undoUnavailable
        }
        return (items.remove(at: index), index)
    }

    func restoreUndo(_ item: UndoItem, at index: Int = 0) {
        let clampedIndex = min(max(0, index), items.count)
        items.insert(item, at: clampedIndex)
        enforceRetentionLimits()
    }

    private func enforceRetentionLimits() {
        if items.count > maxItemCount {
            items.removeLast(items.count - maxItemCount)
        }
        var totalEntries = retainedEntryCount
        // Keep at least the newest entry so the user can always undo the action
        // they just completed, while evicting older entries over the payload cap.
        while items.count > 1 && totalEntries > maxRetainedEntryCount {
            let removed = items.removeLast()
            totalEntries -= removed.retainedEntryCount
        }
    }
}
