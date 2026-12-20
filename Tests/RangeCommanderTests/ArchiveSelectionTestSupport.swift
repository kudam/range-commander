import Foundation
import XCTest
@testable import RangeCommander

/// Selected-entry extraction through the path the app uses (`ArchiveSelectionExtractionPlan`), for
/// the checks that once ran against the removed `ArchiveCopyService.copy` (#270).
enum ArchiveSelectionTestSupport {
    /// Archive paths of browsed items, built like `ArchiveBrowserModel.extractionMembers`.
    static func paths(of items: [ArchiveItem], in index: ArchiveIndex) -> [String] {
        items.map { index.components(for: $0.path).joined(separator: "/") }
    }

    static func plan(_ items: [ArchiveItem], of index: ArchiveIndex, to destination: URL) throws -> ArchiveSelectionExtractionPlan {
        try ArchiveSelectionExtractionPlan(archive: index.archiveURL, paths: paths(of: items, in: index), destination: destination,
                                           sizes: items.map(\.size), expansionApproved: index.expansionApproved,
                                           password: index.password)
    }

    /// Extracts the items and returns the history that holds the Undo.
    @MainActor @discardableResult
    static func extract(_ items: [ArchiveItem], of index: ArchiveIndex, to destination: URL,
                        history: OperationHistory? = nil,
                        progress: @Sendable @escaping (FileOperationProgress) -> Void = { _ in },
                        quarantineCalls: FileQuarantine.Calls = FileQuarantine.Calls(),
                        availableSpace: @escaping ArchiveSafetyPolicy.SpaceReader = { try ArchiveSafetyPolicy.availableBytes($0, at: $1) }) async throws -> OperationHistory {
        let plan = try plan(items, of: index, to: destination)
        let history = history ?? OperationHistory()
        try await plan.execute(using: SafeFileOperations(history: history), progress: progress,
                               quarantineCalls: quarantineCalls, availableSpace: availableSpace)
        return history
    }

    /// A cancelled staging step reports `ArchiveServiceError.cancelled`, a cancelled publication a
    /// cancelled `LocalCopyExecutionFailure` that left nothing behind.
    static func isCleanCancellation(_ error: Error) -> Bool {
        if let failure = error as? LocalCopyExecutionFailure { return failure.wasCancellation && failure.disposition == .clean }
        return error is CancellationError || (error as? ArchiveServiceError) == .cancelled || (error as? ArchiveBrowserError) == .cancelled
    }

    /// Staging folders of selected-entry extraction in the temporary folder.
    static func stagingFolders() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("range-commander-selected-") })
    }

    /// True for the free-space reads of the staging folder, false for the plan's checks of the
    /// temporary folder and the destination.
    static func isStaging(_ url: URL?) -> Bool {
        url?.lastPathComponent.hasPrefix("range-commander-selected-") == true
    }
}
