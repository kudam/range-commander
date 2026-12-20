import Combine
import CryptoKit
import Foundation
import Observation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

let testFolderCopyfileCallback: copyfile_callback_t = { _, _, _, _, _, _ in COPYFILE_CONTINUE }

final class ComparisonCancellationTrigger: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var triggered = false

    var wasTriggered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggered
    }

    func install(_ action: @escaping () -> Void) {
        lock.lock()
        self.action = action
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        triggered = true
        let action = self.action
        lock.unlock()
        action?()
    }
}

final class SnapshotPreparationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var hasBlocked = false
    private let started = DispatchSemaphore(value: 0)
    private let releaseSignal = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    func prepare() {
        lock.lock()
        let shouldBlock = !hasBlocked
        hasBlocked = true
        lock.unlock()
        guard shouldBlock else { return }
        started.signal()
        defer { finished.signal() }
        releaseSignal.wait()
    }

    func release() { releaseSignal.signal() }

    func waitUntilStarted() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.started.wait(timeout: .now() + 5) == .success)
            }
        }
    }

    func waitUntilFinished() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.finished.wait(timeout: .now() + 5) == .success)
            }
        }
    }
}

final class SearchRegexCancellationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0
    func shouldCancel(after maximumChecks: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        checks += 1
        return checks > maximumChecks
    }
}

final class ArrayFolderSizeIterator: FolderSizeNodeIterator {
    private var nodes: [FolderSizeNode]
    init(_ nodes: [FolderSizeNode]) { self.nodes = nodes }
    func next() -> FolderSizeNode? { nodes.isEmpty ? nil : nodes.removeFirst() }
}

final class TaskCancellationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?
    private var cancellationRequested = false

    func install(_ task: Task<Void, Error>) {
        lock.lock()
        self.task = task
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

@MainActor
final class TestDraggingInfo: NSObject, @preconcurrency NSDraggingInfo {
    let draggingSourceOperationMask: NSDragOperation
    let draggingPasteboard: NSPasteboard
    let draggingSequenceNumber: Int

    init(sourceOperationMask: NSDragOperation, pasteboard: NSPasteboard, sequenceNumber: Int = 1) {
        self.draggingSourceOperationMask = sourceOperationMask
        self.draggingPasteboard = pasteboard
        self.draggingSequenceNumber = sequenceNumber
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}

final class DropFeedbackTableView: NSTableView {
    var reportedDropRows: [Int] = []
    var reportedDropOperations: [DropOperation] = []

    override func setDropRow(_ row: Int, dropOperation: NSTableView.DropOperation) {
        reportedDropRows.append(row)
        reportedDropOperations.append(dropOperation)
        super.setDropRow(row, dropOperation: dropOperation)
    }
}


/// Unusual flags and an agent name, so that any rewritten value is noticed. Tests never ask the
/// system for a value, because it may record each one.
let testQuarantineValue = Data("01c3;65f0a1b2;Test Agent;11111111-2222-3333-4444-555555555555".utf8)

extension FileQuarantineSource {
    static let test = fixed(FileQuarantine(value: testQuarantineValue))
}

actor BlockingUploadFTPBackend: FTPTransportBackend {
    private var uploadStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var uploadContinuation: CheckedContinuation<Void, Never>?

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { [] }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        TransferResult(destination: localURL, byteCount: 0)
    }

    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Date {
        uploadStarted = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { uploadContinuation = $0 }
        return Date()
    }

    func disconnect(_ session: RemoteSession) async {}

    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool, options: FTPConnectionOptions) async throws {}

    func waitUntilUploadStarted() async throws {
        if uploadStarted { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitUploadStartedSignal()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw SFTPConnectionError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func awaitUploadStartedSignal() async {
        if uploadStarted { return }
        await withCheckedContinuation { continuation in
            if uploadStarted { continuation.resume(); return }
            startWaiters.append(continuation)
        }
    }

    func releaseUpload() {
        uploadContinuation?.resume()
        uploadContinuation = nil
    }
}

actor DisconnectCountingFTPBackend: FTPTransportBackend {
    private(set) var disconnectCount = 0
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { [] }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        TransferResult(destination: localURL, byteCount: 0)
    }

    func disconnect(_ session: RemoteSession) async {
        disconnectCount += 1
        for waiter in disconnectWaiters { waiter.resume() }
        disconnectWaiters.removeAll()
    }

    func waitUntilDisconnected(timeout: TimeInterval = 5) async throws {
        if disconnectCount > 0 { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitDisconnectSignal()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw SFTPConnectionError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func awaitDisconnectSignal() async {
        if disconnectCount > 0 { return }
        await withCheckedContinuation { continuation in
            if disconnectCount > 0 { continuation.resume(); return }
            disconnectWaiters.append(continuation)
        }
    }
}

actor BlockingDownloadFTPBackend: FTPTransportBackend {
    private(set) var downloadedTo: URL?
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var downloadContinuation: CheckedContinuation<Void, Never>?

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        RemoteSession(location: location)
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] { [RemoteEntry(name: "payload.bin", isDirectory: false, size: 1, modified: nil)] }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource, options: FTPConnectionOptions) async throws -> TransferResult {
        downloadedTo = localURL
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { downloadContinuation = $0 }
        try Task.checkCancellation()
        try Data([1]).write(to: localURL)
        return TransferResult(destination: localURL, byteCount: 1)
    }

    func disconnect(_ session: RemoteSession) async {}

    func waitUntilStarted() async throws {
        if started { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitStartedSignal()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw SFTPConnectionError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func awaitStartedSignal() async {
        if started { return }
        await withCheckedContinuation { continuation in
            if started { continuation.resume(); return }
            startWaiters.append(continuation)
        }
    }

    func releaseDownload() {
        downloadContinuation?.resume()
        downloadContinuation = nil
    }
}

final class FolderComparisonFixtureReader: FolderComparisonReading, @unchecked Sendable {
    private struct Node {
        let type: FolderComparisonItemType
        let size: Int64?
        let modified: Date?
        let hidden: Bool
        let children: [String]
        let linkTarget: String?
    }

    private let lock = NSLock()
    private var nodes: [String: Node] = [:]
    private var enumerationFailures: Set<String> = []
    private var metadataChanges: Set<String> = []
    private var metadataReads: [String: Int] = [:]
    private var childrenReads: [String: Int] = [:]
    private var changedChildren: [String: [String]] = [:]
    private var permissionRequired: Set<String> = []
    private var metadataDelay: TimeInterval = 0

    func addDirectory(_ url: URL, children: [String]) {
        lock.lock()
        nodes[key(url)] = Node(type: .directory, size: nil, modified: nil, hidden: false, children: children, linkTarget: nil)
        lock.unlock()
    }

    func addFile(_ url: URL, size: Int64, modified: Date = Date(timeIntervalSince1970: 1_000)) {
        lock.lock()
        nodes[key(url)] = Node(
            type: .file, size: size, modified: modified, hidden: url.lastPathComponent.hasPrefix("."),
            children: [], linkTarget: nil
        )
        lock.unlock()
    }

    func addLink(_ url: URL, target: String) {
        lock.lock()
        nodes[key(url)] = Node(
            type: .symbolicLink, size: Int64(target.utf8.count), modified: Date(timeIntervalSince1970: 1_000),
            hidden: url.lastPathComponent.hasPrefix("."), children: [], linkTarget: target
        )
        lock.unlock()
    }

    func setEnumerationFailure(at url: URL) {
        lock.lock()
        enumerationFailures.insert(key(url))
        lock.unlock()
    }

    func changeMetadataOnVerification(at url: URL) {
        lock.lock()
        metadataChanges.insert(key(url))
        lock.unlock()
    }

    func changeChildrenOnVerification(at url: URL, to children: [String]) {
        lock.lock()
        changedChildren[key(url)] = children
        lock.unlock()
    }

    func requirePermission(at url: URL) {
        lock.lock()
        permissionRequired.insert(key(url))
        lock.unlock()
    }

    func grantPermission(at url: URL) {
        lock.lock()
        permissionRequired.remove(key(url))
        lock.unlock()
    }

    func setMetadataDelay(_ delay: TimeInterval) {
        lock.lock()
        metadataDelay = delay
        lock.unlock()
    }

    func metadata(at url: URL) throws -> FolderComparisonFileMetadata {
        lock.lock()
        let delay = metadataDelay
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.lock()
        defer { lock.unlock() }
        let path = key(url)
        if permissionRequired.contains(path) { throw FolderComparisonError.permissionRequired(url.standardizedFileURL) }
        guard let node = nodes[path] else { throw FolderComparisonError.missingRoot(url.standardizedFileURL) }
        metadataReads[path, default: 0] += 1
        let changed = metadataChanges.contains(path) && metadataReads[path, default: 0] > 1
        return FolderComparisonFileMetadata(
            type: node.type,
            size: node.size,
            modified: node.modified,
            isHidden: node.hidden,
            fingerprint: FolderComparisonFingerprint(
                device: 1, inode: UInt64(path.utf8.reduce(0) { $0 + Int($1) }),
                mode: 1, size: node.size ?? 0,
                modificationSeconds: changed ? 2 : 1, modificationNanoseconds: 0,
                changeSeconds: 1, changeNanoseconds: 0
            )
        )
    }

    func children(at directoryURL: URL, includeHidden: Bool) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let path = key(directoryURL)
        if permissionRequired.contains(path) { throw FolderComparisonError.permissionRequired(directoryURL.standardizedFileURL) }
        if enumerationFailures.contains(path) { throw FolderComparisonError.enumerationFailed(directoryURL.standardizedFileURL) }
        guard let node = nodes[path], node.type == .directory else {
            throw FolderComparisonError.enumerationFailed(directoryURL.standardizedFileURL)
        }
        childrenReads[path, default: 0] += 1
        if childrenReads[path, default: 0] > 1, let changed = changedChildren[path] { return changed }
        return node.children
    }

    func symbolicLinkTarget(at url: URL) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let path = key(url)
        guard let node = nodes[path], node.type == .symbolicLink, let target = node.linkTarget else {
            throw FolderComparisonError.itemReadFailed(url.standardizedFileURL)
        }
        return target
    }

    private func key(_ url: URL) -> String { url.standardizedFileURL.path }
}

final class ComparisonProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [FolderComparisonProgress] = []

    var values: [FolderComparisonProgress] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func append(_ value: FolderComparisonProgress) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }
}

@MainActor
final class ControlledFileOperationRunner: FileOperationRunning {
    struct Invocation: Equatable {
        let kind: FileOperationProgress.Kind
        let sources: [URL]
        let targetDirectory: URL
        var destinationName: String? = nil
    }

    private(set) var invocations: [Invocation] = []
    private(set) var batchPlans: [FolderCopyPlan] = []
    private(set) var conflictChoices: [String] = []
    private(set) var maximumConcurrentOperations = 0
    private var activeOperations = 0
    private var continuations: [CheckedContinuation<Void, Error>] = []

    func copyAsync(_ sources: [URL], to targetDirectory: URL, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await run(.copy, sources: sources, targetDirectory: targetDirectory)
        return []
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        await resolveExistingDestination(sources, targetDirectory: targetDirectory,
                                         destinationName: destinationName, resolver: resolveConflict)
        try await run(.copy, sources: sources, targetDirectory: targetDirectory,
                      destinationName: destinationName)
        return []
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await run(.move, sources: sources, targetDirectory: targetDirectory)
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await run(.move, sources: sources, targetDirectory: targetDirectory)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        batchPlans.append(plan)
        try await run(.copy, sources: plan.files.map(\.sourceURL), targetDirectory: plan.destinationRoot)
    }

    func finishNext(error: Error? = nil) {
        guard !continuations.isEmpty else { return }
        let continuation = continuations.removeFirst()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private func resolveExistingDestination(_ sources: [URL], targetDirectory: URL,
                                            destinationName: String?, resolver: CopyConflictResolver) async {
        guard let source = sources.first else { return }
        let destination = targetDirectory.appendingPathComponent(destinationName ?? source.lastPathComponent)
        guard FileManager.default.fileExists(atPath: destination.path) else { return }
        let decision = await resolver(source, destination)
        switch decision.choice {
        case .skip: conflictChoices.append("skip")
        case .keepBoth: conflictChoices.append("keepBoth")
        case .replace: conflictChoices.append("replace")
        case .cancel: conflictChoices.append("cancel")
        }
    }

    private func run(_ kind: FileOperationProgress.Kind, sources: [URL], targetDirectory: URL,
                     destinationName: String? = nil) async throws {
        activeOperations += 1
        maximumConcurrentOperations = max(maximumConcurrentOperations, activeOperations)
        invocations.append(Invocation(kind: kind, sources: sources, targetDirectory: targetDirectory,
                                      destinationName: destinationName))
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    continuations.append(continuation)
                }
            } onCancel: {
                Task { @MainActor in self.finishNext(error: CancellationError()) }
            }
        } catch {
            activeOperations -= 1
            throw error
        }
        activeOperations -= 1
    }
}

final class CopyConflictPromptRecorder: @unchecked Sendable {
    struct Prompt {
        let source: URL
        let destination: URL
        let choice: String
    }

    private let lock = NSLock()
    private var prompts: [Prompt] = []

    var values: [Prompt] {
        lock.lock()
        defer { lock.unlock() }
        return prompts
    }

    func append(source: URL, destination: URL, choice: String) {
        lock.lock()
        prompts.append(Prompt(source: source.standardizedFileURL,
                              destination: destination.standardizedFileURL,
                              choice: choice))
        lock.unlock()
    }
}

final class CopyFaultOneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var didClaim = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !didClaim else { return false }
        didClaim = true
        return true
    }
}

final class CopyConflictPromptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

final class CopyFaultURLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedURL: URL?

    var value: URL? {
        lock.lock()
        defer { lock.unlock() }
        return recordedURL
    }

    func record(_ url: URL) {
        lock.lock()
        recordedURL = url.standardizedFileURL
        lock.unlock()
    }
}

@MainActor
final class TestContinuationGate {
    private var released = false
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var waitingID: UUID?
    private(set) var isWaiting = false

    var isReleased: Bool { released }

    func wait(timeoutNanoseconds: UInt64? = nil) async -> Bool {
        guard !released else { return true }
        return await withCheckedContinuation { continuation in
            precondition(self.continuation == nil, "TestContinuationGate supports one waiter")
            self.continuation = continuation
            isWaiting = true
            guard let timeoutNanoseconds else { return }
            let id = UUID()
            waitingID = id
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) }
                catch { return }
                self?.expireWait(id: id)
            }
        }
    }

    func release() {
        guard !released else { return }
        released = true
        timeoutTask?.cancel()
        timeoutTask = nil
        waitingID = nil
        isWaiting = false
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: true)
    }

    private func expireWait(id: UUID) {
        guard waitingID == id else { return }
        waitingID = nil
        timeoutTask = nil
        isWaiting = false
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: false)
    }
}

struct TestRunnerGateTimeout: Error, CustomStringConvertible {
    let description: String
}

@MainActor
final class BlockingSafeFileOperationRunner: FileOperationRunning {
    private let operations: SafeFileOperations
    private let startGate = TestContinuationGate()
    private let holdAfterFirstCompletion: Bool
    private let completionGate = TestContinuationGate()
    private(set) var isBlocked = false
    private(set) var isBlockedAfterCompletion = false
    private var didBlockFirstOperation = false

    init(operations: SafeFileOperations, holdAfterFirstCompletion: Bool = false) {
        self.operations = operations
        self.holdAfterFirstCompletion = holdAfterFirstCompletion
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await waitForStartGate()
        let results = try await operations.copyAsync(sources, to: targetDirectory, progress: progress)
        try await waitForCompletionGate()
        return results
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await waitForStartGate()
        guard sources.count == expectedSourceIdentities.count else {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        for (source, identity) in zip(sources, expectedSourceIdentities) where !identity.matches(at: source) {
            throw FileManagerError.copySourceChanged(source)
        }
        guard expectedTargetIdentity.matches(at: targetDirectory) else {
            throw FileManagerError.itemChangedSinceOperation(targetDirectory)
        }
        let results = try await operations.copyAsync(sources, to: targetDirectory,
                                                     expectedTargetIdentity: expectedTargetIdentity,
                                                     progress: progress)
        try await waitForCompletionGate()
        return results
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL, progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await operations.moveAsync(sources, to: targetDirectory, progress: progress)
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await operations.moveAsync(sources, to: targetDirectory,
                                       expectedSourceIdentities: expectedSourceIdentities,
                                       expectedTargetIdentity: expectedTargetIdentity,
                                       progress: progress)
    }

    private func waitForStartGate() async throws {
        if !didBlockFirstOperation {
            didBlockFirstOperation = true
            isBlocked = true
            let wasReleased = await startGate.wait(timeoutNanoseconds: 5_000_000_000)
            isBlocked = false
            guard wasReleased else {
                throw TestRunnerGateTimeout(description: "Initial runner gate timed out; \(gateDiagnostics)")
            }
        }
    }

    private func waitForCompletionGate() async throws {
        if holdAfterFirstCompletion {
            isBlockedAfterCompletion = true
            let wasReleased = await completionGate.wait(timeoutNanoseconds: 5_000_000_000)
            isBlockedAfterCompletion = false
            guard wasReleased else {
                throw TestRunnerGateTimeout(description: "Completion runner gate timed out; \(gateDiagnostics)")
            }
        }
    }

    var gateDiagnostics: String {
        "start(released=\(startGate.isReleased), waiting=\(startGate.isWaiting)), " +
        "completion(released=\(completionGate.isReleased), waiting=\(completionGate.isWaiting))"
    }

    func release() { startGate.release() }

    func releaseAfterCompletion() { completionGate.release() }
}

final class BlockingArchiveService: ArchiveService, @unchecked Sendable {
    private let lock = NSLock()
    private var startedValue = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    var hasStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return startedValue
    }

    func createArchive(
        _ sources: [URL],
        format: ArchiveFormat,
        level: ArchiveCompressionLevel,
        destination: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult {
        progress?(.init(completedItems: 0, totalItems: sources.count, operation: .creating))
        await waitForRelease()
        try Task.checkCancellation()
        return ArchiveResult(archive: destination, itemCount: sources.count)
    }

    func extractArchive(
        _ archive: URL,
        to destination: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult {
        progress?(.init(completedItems: 0, totalItems: nil, operation: .extracting))
        await waitForRelease()
        try Task.checkCancellation()
        return ArchiveResult(archive: archive, itemCount: 0)
    }

    func release() {
        lock.lock()
        let continuation = releaseContinuation
        releaseContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            startedValue = true
            releaseContinuation = continuation
            lock.unlock()
        }
    }
}

final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedValues: [FileOperationProgress] = []

    var values: [FileOperationProgress] {
        lock.lock()
        defer { lock.unlock() }
        return recordedValues
    }

    func append(_ progress: FileOperationProgress) {
        lock.lock()
        recordedValues.append(progress)
        lock.unlock()
    }
}

actor ConflictCounter {
    var count = 0
    func choose(_ choice: CopyConflictChoice, all: Bool = false) -> CopyConflictDecision {
        count += 1
        return CopyConflictDecision(choice: choice, applyToRemaining: all)
    }
}


// A monotonic deadline turns a stalled asynchronous test into a focused failure.
extension XCTestCase {
    @MainActor
    func awaitState<Object: Observable>(
        of _: Object,
        description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        try await awaitObservation(
            description: description,
            timeout: timeout,
            file: file,
            line: line,
            condition
        )
    }

    @MainActor
    func awaitObservation(
        description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        if condition() { return }
        let ready = expectation(description: description)
        var fulfilled = false
        var stopped = false
        func step() {
            guard !fulfilled, !stopped else { return }
            let matched = withObservationTracking {
                condition()
            } onChange: {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { step() }
                }
            }
            if matched {
                fulfilled = true
                ready.fulfill()
            }
        }
        step()
        if !fulfilled {
            await fulfillment(of: [ready], timeout: timeout)
        }
        stopped = true
        if !condition() {
            throw TestConditionTimeout(description: "\(file):\(line): Timed out waiting for \(description)")
        }
    }

    @MainActor
    func observeTrackedChanges(
        of read: @escaping @MainActor () -> Void,
        onChange: @escaping @MainActor () -> Void
    ) -> @MainActor () -> Void {
        var active = true
        func track() {
            guard active else { return }
            withObservationTracking {
                read()
            } onChange: {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard active else { return }
                        onChange()
                        track()
                    }
                }
            }
        }
        track()
        return { active = false }
    }

    @MainActor
    func awaitState<Object: ObservableObject>(
        of object: Object,
        description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        try await awaitCondition(
            on: [object.objectWillChange.map { _ in () }.eraseToAnyPublisher()],
            description: description,
            timeout: timeout,
            file: file,
            line: line,
            condition
        )
    }

    @MainActor
    func awaitCondition(
        on publishers: [AnyPublisher<Void, Never>],
        description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        if condition() { return }
        let ready = expectation(description: description)
        var fulfilled = false
        var cancellables: [AnyCancellable] = []
        let evaluate = { @MainActor in
            guard !fulfilled, condition() else { return }
            fulfilled = true
            cancellables.forEach { $0.cancel() }
            cancellables.removeAll()
            ready.fulfill()
        }
        for publisher in publishers {
            cancellables.append(
                publisher.sink { _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { evaluate() }
                    }
                }
            )
        }
        evaluate()
        await fulfillment(of: [ready], timeout: timeout)
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        if !condition() {
            throw TestConditionTimeout(description: "\(file):\(line): Timed out waiting for \(description)")
        }
    }

    @MainActor
    func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw TestConditionTimeout(description: "\(file):\(line): Timed out waiting for \(description)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func ownedTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private struct TestConditionTimeout: Error, CustomStringConvertible {
    let description: String
}

extension XCTestCase {
    /// `calls` with a Trash that this test owns: each item is renamed into a new folder in the
    /// temporary directory, which is returned as its place in the Trash. Undo and rollback move it
    /// back as from the real Trash, which tests never use. The folder is removed after the test.
    func isolatedTrashCalls(_ calls: FileOperationCalls = FileOperationCalls()) -> FileOperationCalls {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderTestTrash-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var calls = calls
        calls.trash = { item in
            let place = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let trashed = place.appendingPathComponent(item.lastPathComponent)
            guard renamex_np(item.path, trashed.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return trashed
        }
        return calls
    }
}
