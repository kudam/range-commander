import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct ArchiveCreationPreferences {
    static let formatKey = "archiveCreationFormat"
    static let levelKey = "archiveCreationCompressionLevel"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var format: ArchiveFormat {
        defaults.string(forKey: Self.formatKey).flatMap(ArchiveFormat.init(rawValue:)) ?? .zip
    }

    func level(for format: ArchiveFormat) -> ArchiveCompressionLevel {
        guard let stored = defaults.string(forKey: Self.levelKey)
            .flatMap(ArchiveCompressionLevel.init(rawValue:)),
            ArchiveCompressionLevel.levels(for: format).contains(stored) else {
            return .normal
        }
        return stored
    }

    func save(format: ArchiveFormat, level: ArchiveCompressionLevel) {
        defaults.set(format.rawValue, forKey: Self.formatKey)
        if ArchiveCompressionLevel.levels(for: format).contains(level) {
            defaults.set(level.rawValue, forKey: Self.levelKey)
        }
    }
}

enum ArchiveCreationNaming {
    private static let suffixes = [".tar.gz", ".tar.xz", ".tgz", ".txz", ".tar", ".zip", ".7z"]

    /// Title shown in the Format field of Create Archive.
    static func title(for format: ArchiveFormat, locale: Locale = .current) -> String {
        switch format {
        case .zip: L10n.string("archive.create.format.zip", locale: locale)
        case .tar: L10n.string("archive.create.format.tar", locale: locale)
        case .tarGz: L10n.string("archive.create.format.tarGz", locale: locale)
        case .tarXz: L10n.string("archive.create.format.tarXz", locale: locale)
        case .sevenZip: L10n.string("archive.create.format.sevenZip", locale: locale)
        }
    }

    /// The Format field titles as one localized list, so Help cannot drift from it (#244).
    static func formatListDescription(locale: Locale = .current) -> String {
        ArchiveFormat.allCases
            .map { title(for: $0, locale: locale) }
            .formatted(.list(type: .and).locale(locale))
    }

    static func format(forAccessoryIndex index: Int) -> ArchiveFormat? {
        guard ArchiveFormat.allCases.indices.contains(index) else { return nil }
        return ArchiveFormat.allCases[index]
    }

    static func defaultName(for sources: [URL], format: ArchiveFormat) -> String {
        let stem = sources.count == 1
            ? sources[0].lastPathComponent
            : L10n.string("archive.create.defaultName")
        return stem + "." + format.fileExtension
    }

    static func destinationURL(_ destination: URL, matching format: ArchiveFormat) -> URL {
        let stem = Self.stem(from: destination.lastPathComponent)
        let name = (stem.isEmpty ? L10n.string("archive.create.defaultName") : stem) + "." + format.fileExtension
        return destination.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
    }

    static func stem(from name: String) -> String {
        let lowercased = name.lowercased()
        return suffixes.first(where: { lowercased.hasSuffix($0) })
            .map { String(name.dropLast($0.count)) } ?? name
    }

    @discardableResult
    static func validateDestination(_ url: URL, matching format: ArchiveFormat) throws -> URL {
        let destination = destinationURL(url, matching: format)
        var info = stat()
        let (result, systemError) = destination.path.withCString {
            (Darwin.lstat($0, &info), errno)
        }
        if result == 0 {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteFileExistsError,
                userInfo: [NSLocalizedDescriptionKey: L10n.string("archive.create.collision", destination.lastPathComponent)]
            )
        }
        guard systemError == ENOENT else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: L10n.string("archive.create.collisionCheckFailed", destination.lastPathComponent)]
            )
        }
        return destination
    }
}

private final class ArchiveFormatSavePanelAccessory: NSObject {
    private weak var panel: NSSavePanel?
    private let popup: NSPopUpButton
    private let levelPopup: NSPopUpButton
    private var availableLevels: [ArchiveCompressionLevel] = []
    private var preferredLevel: ArchiveCompressionLevel
    let view: NSView
    var format: ArchiveFormat {
        ArchiveCreationNaming.format(forAccessoryIndex: popup.indexOfSelectedItem) ?? .zip
    }
    var level: ArchiveCompressionLevel {
        let index = levelPopup.indexOfSelectedItem
        guard availableLevels.indices.contains(index) else { return .normal }
        return availableLevels[index]
    }

    init(panel: NSSavePanel, initialFormat: ArchiveFormat = .zip, initialLevel: ArchiveCompressionLevel = .normal) {
        self.panel = panel
        self.preferredLevel = initialLevel
        popup = NSPopUpButton(frame: .zero, pullsDown: false)
        levelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        let formatLabel = NSTextField(labelWithString: L10n.string("archive.create.format"))
        let compressionLabel = NSTextField(labelWithString: L10n.string("archive.create.compression"))
        popup.setAccessibilityLabel(L10n.string("archive.create.format"))
        levelPopup.setAccessibilityLabel(L10n.string("archive.create.compression"))
        let stack = NSStackView(views: [formatLabel, popup, compressionLabel, levelPopup])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.setCustomSpacing(16, after: popup)
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 20, bottom: 8, right: 20)
        view = stack
        super.init()

        for (index, format) in ArchiveFormat.allCases.enumerated() {
            popup.addItem(withTitle: ArchiveCreationNaming.title(for: format))
            popup.item(at: index)?.tag = index
        }
        if let initialIndex = ArchiveFormat.allCases.firstIndex(of: initialFormat) {
            popup.selectItem(at: initialIndex)
        }
        popup.target = self
        popup.action = #selector(formatChanged(_:))
        levelPopup.target = self
        levelPopup.action = #selector(levelChanged(_:))
        updateLevelPopup(for: initialFormat)
    }

    @objc private func formatChanged(_ sender: NSPopUpButton) {
        guard let selectedFormat = ArchiveCreationNaming.format(forAccessoryIndex: sender.indexOfSelectedItem) else { return }
        updateLevelPopup(for: selectedFormat)
        guard let panel else { return }
        let stem = ArchiveCreationNaming.stem(from: panel.nameFieldStringValue)
        panel.nameFieldStringValue = (stem.isEmpty ? L10n.string("archive.create.defaultName") : stem) + "." + selectedFormat.fileExtension
        panel.allowedContentTypes = [UTType(filenameExtension: selectedFormat.fileExtension) ?? .data]
    }

    @objc private func levelChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        if availableLevels.indices.contains(index) {
            preferredLevel = availableLevels[index]
        }
    }

    private func updateLevelPopup(for format: ArchiveFormat) {
        let levels = ArchiveCompressionLevel.levels(for: format)
        availableLevels = levels
        levelPopup.removeAllItems()
        if levels.isEmpty {
            levelPopup.addItem(withTitle: "—")
            levelPopup.isEnabled = false
            return
        }
        for (index, level) in levels.enumerated() {
            levelPopup.addItem(withTitle: Self.title(for: level))
            levelPopup.item(at: index)?.tag = index
        }
        let chosen = levels.contains(preferredLevel) ? preferredLevel : .normal
        if let chosenIndex = levels.firstIndex(of: chosen) {
            levelPopup.selectItem(at: chosenIndex)
        }
        levelPopup.isEnabled = true
    }

    static func title(for level: ArchiveCompressionLevel) -> String {
        switch level {
        case .store: L10n.string("archive.create.level.store")
        case .fast: L10n.string("archive.create.level.fast")
        case .normal: L10n.string("archive.create.level.normal")
        case .best: L10n.string("archive.create.level.best")
        }
    }
}

private final class ArchiveSavePanelValidator: NSObject, NSOpenSavePanelDelegate {
    private let formatAccessory: ArchiveFormatSavePanelAccessory

    init(formatAccessory: ArchiveFormatSavePanelAccessory) {
        self.formatAccessory = formatAccessory
    }

    func panel(_ sender: Any, validate url: URL) throws {
        try ArchiveCreationNaming.validateDestination(url, matching: formatAccessory.format)
    }
}
extension AppModel {
    var archiveExtractionUnavailableReason: String? {
        if !guardMutationAvailable() || !queuedFileOperations.isEmpty { return L10n.string("archive.copy.unavailable.busy") }
        if inactive.isRemoteReadOnly || inactive.isBrowsingArchive || !inactive.directory.isFileURL {
            return L10n.string("archive.copy.unavailable.remote")
        }
        guard !active.visibleArchiveSelection.isEmpty else { return L10n.string("archive.selected.unavailable") }
        if let browser = active.archiveBrowser {
            let selected = browser.visibleItems.filter { active.visibleArchiveSelection.contains($0.path) }
            if selected.count == active.visibleArchiveSelection.count && selected.allSatisfy({ $0.kind == .file || $0.kind == .directory }) { return nil }
        }
        return L10n.string("archive.selected.unavailable")
    }

    func prepareArchiveSelectionExtraction(destination: URL? = nil) throws -> ArchiveSelectionExtractionPlan {
        guard archiveExtractionUnavailableReason == nil, let browser = active.archiveBrowser else {
            throw ArchiveBrowserError.copySelection
        }
        let items = browser.visibleItems.filter { active.visibleArchiveSelection.contains($0.path) }
        let members = try browser.extractionMembers(for: items)
        // Bind confirmation to the archive that populated the visible rows.
        try browser.validateExtractionSource()
        return try ArchiveSelectionExtractionPlan(archive: browser.archiveURL, paths: members.map(\.path), destination: destination ?? inactive.directory,
                                                      sizes: members.map(\.size), expansionApproved: browser.expansionApproved,
                                                      password: browser.archivePassword)
    }

    func extractSelectedArchiveEntries(destination: URL? = nil) {
        guard archiveExtractionUnavailableReason == nil else {
            presentError(archiveExtractionUnavailableReason); return
        }
        if destination == nil { endQuickViewForOtherPanelTarget() }
        do {
            var plan = try prepareArchiveSelectionExtraction(destination: destination)
            let alert = NSAlert()
            alert.messageText = L10n.string("archive.selected.title")
            alert.informativeText = L10n.string("archive.selected.confirm", plan.destination.path, plan.paths.prefix(20).joined(separator: "\n"))
            if plan.requiresExpansionConfirmation { alert.informativeText += "\n\n" + L10n.string("archive.expansion.warning") }
            alert.addButton(withTitle: L10n.string("toolbar.extract"))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            // Keep the existing archive safety confirmation, with an editable target
            // in confirmation mode rather than stacking a second prompt in front of it.
            let folder = confirmsCopyAndMove ? NSTextField(string: plan.destination.path) : nil
            if let folder {
                folder.setAccessibilityLabel(L10n.string("transfer.confirm.destination"))
                folder.frame = NSRect(x: 0, y: 0, width: 480, height: 24)
                alert.accessoryView = folder
                alert.window.initialFirstResponder = folder
            }
            guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }
            if let folder {
                let confirmedTarget = try Self.validatedArchiveTransferDestination(folder.stringValue)
                if confirmedTarget.path != plan.destination.path {
                    plan = try plan.retargeted(to: confirmedTarget)
                }
            }
            confirmArchiveSelectionExtraction(plan, approveExpansion: true, offerDestinationRecovery: true)
        } catch {
            if let chosen = archiveCollisionDestination(error, destination: destination ?? inactive.directory) {
                extractSelectedArchiveEntries(destination: chosen)
            } else if !isArchiveDestinationCollision(error) { presentError(error.localizedDescription) }
        }
    }

    func confirmArchiveSelectionExtraction(_ plan: ArchiveSelectionExtractionPlan, approveExpansion: Bool = false,
                                           offerDestinationRecovery: Bool = false) {
        guard guardMutationAvailable(), queuedFileOperations.isEmpty else { return }
        do {
            try plan.validate()
            let id = UUID()
            retainNestedArchiveCopies(for: [plan.archive], id: id)
            activeMutationFootprint = FileMutationFootprint([plan.archive, plan.destination])
            mutationState = MutationState(id: id, progress: MutationProgress(kind: .archiveExtract, completed: 0, total: plan.topLevelNames.count))
            let runner = fileOperationRunner
            let paths = plan.transferPaths, shortPaths = plan.transferSummary
            let updateProgress: @MainActor @Sendable (FileOperationProgress) -> Void = { [weak self] progress in
                self?.updateArchiveProgress(
                    .init(completedItems: progress.completed, totalItems: progress.total, operation: .extracting,
                          completedBytes: progress.completedBytes.map { UInt64(max($0, 0)) }, totalBytes: progress.totalBytes.map { UInt64(max($0, 0)) }),
                    id: id
                )
            }
            archiveTask = Task { @MainActor [weak self] in
                defer { self?.releaseNestedArchiveCopies(id: id) }
                do {
                    try await plan.execute(using: runner, progress: { progress in
                        Task { @MainActor in
                            updateProgress(progress)
                        }
                    }, approveExpansion: approveExpansion)
                    self?.completeMutation(id: id, paths: paths, shortPaths: shortPaths)
                } catch {
                    self?.completeMutation(id: id, error: error, paths: paths, shortPaths: shortPaths)
                    if offerDestinationRecovery { self?.recoverArchiveSelection(plan, error: error, approveExpansion: approveExpansion) }
                }
            }
        } catch {
            presentError(error.localizedDescription)
            if offerDestinationRecovery { recoverArchiveSelection(plan, error: error, approveExpansion: approveExpansion) }
        }
    }

    private func recoverArchiveSelection(_ plan: ArchiveSelectionExtractionPlan, error: Error, approveExpansion: Bool) {
        guard isArchiveDestinationCollision(error) else { return }
        presentError(nil)
        guard let destination = archiveCollisionDestination(error, destination: plan.destination) else { return }
        do {
            let retry = try plan.retargeted(to: destination)
            confirmArchiveSelectionExtraction(retry, approveExpansion: approveExpansion, offerDestinationRecovery: true)
        } catch {
            if isArchiveDestinationCollision(error) { recoverArchiveSelection(plan, error: error, approveExpansion: approveExpansion) }
            else { presentError(error.localizedDescription) }
        }
    }

    private func chooseArchiveDestination(_ destination: URL) -> URL? {
        guard !isQuitting else { return nil }
        let picker = NSOpenPanel()
        picker.title = L10n.string("archive.extract.chooseTitle")
        picker.message = L10n.string("archive.extract.chooseMessage")
        picker.prompt = L10n.string("archive.extract.chooseDestination")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        picker.directoryURL = destination
        return picker.runModal() == .OK ? picker.url : nil
    }

    private func isArchiveDestinationCollision(_ error: Error) -> Bool {
        if case ArchiveServiceError.destinationCollision = error { return true }
        if case ArchiveBrowserError.destinationCollision = error { return true }
        if case FileManagerError.destinationExists = error { return true }
        return false
    }

    private func archiveCollisionDestination(_ error: Error, destination: URL) -> URL? {
        guard isArchiveDestinationCollision(error) else { return nil }
        let alert = NSAlert()
        alert.messageText = L10n.string("archive.extract.collisionTitle")
        alert.informativeText = error.localizedDescription + "\n\n" + L10n.string("archive.extract.chooseMessage")
        alert.addButton(withTitle: L10n.string("archive.extract.chooseAnother"))
        alert.addButton(withTitle: L10n.string("dialog.cancel"))
        guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return nil }
        return chooseArchiveDestination(destination)
    }

    /// Largest nested archive extracted without asking first (#224).
    static let nestedArchiveConfirmationLimit: UInt64 = 100 * 1024 * 1024

    func retainNestedArchiveCopies(for urls: [URL], id: UUID) {
        var leases: [NestedArchiveLease] = []
        var copies: [NestedArchiveCopy] = []
        let allTabs = leftTabs + rightTabs
        for url in urls {
            for tab in allTabs {
                if let copy = tab.nestedArchiveCopy(for: url), let lease = NestedArchiveLease(copy) {
                    leases.append(lease)
                    copies.append(copy)
                    break
                }
            }
        }
        if !leases.isEmpty {
            activeNestedArchiveLeases[id] = leases
            activeNestedArchiveCopies[id] = copies
        }
    }

    func releaseNestedArchiveCopies(id: UUID) {
        let leases = activeNestedArchiveLeases.removeValue(forKey: id) ?? []
        activeNestedArchiveCopies.removeValue(forKey: id)
        for lease in leases { lease.release() }
    }

    func openArchiveSelection(in panelID: PanelID) {
        activate(panelID)
        let panel = active
        guard !panel.isExtractingNestedArchive,
              let browser = panel.archiveBrowser, panel.visibleArchiveSelection.count == 1,
              let item = browser.visibleItems.first(where: { panel.visibleArchiveSelection.contains($0.path) }) else { return }
        if item.isDirectory { panel.openArchiveSelection(); return }
        if item.kind == .file && ArchiveIndex.isBrowsableExtension(URL(fileURLWithPath: item.name)) {
            openNestedArchive(item, in: panel)
            return
        }
        openArchiveMemberInViewer(item, in: panel, browser: browser)
    }

    func previewArchiveSelection(in panelID: PanelID) {
        activate(panelID)
        let panel = active
        guard !panel.isExtractingNestedArchive,
              let browser = panel.archiveBrowser, panel.visibleArchiveSelection.count == 1,
              let item = browser.visibleItems.first(where: { panel.visibleArchiveSelection.contains($0.path) }) else { return }
        if item.isDirectory { panel.openArchiveSelection(); return }
        openArchiveMemberInViewer(item, in: panel, browser: browser)
    }

    private func openNestedArchive(_ item: ArchiveItem, in panel: PanelModel) {
        guard panel.archiveDepth < panel.maxArchiveDepth else {
            panel.setArchiveLoadError(L10n.string("archive.nested.depthLimit", Int64(panel.maxArchiveDepth)))
            return
        }
        guard item.size <= ArchiveIndex.maximumArchiveBytes else {
            panel.setArchiveLoadError(ArchiveBrowserError.archiveTooLarge.localizedDescription)
            return
        }
        guard item.size <= ArchiveCopyService.maximumFileBytes else {
            panel.setArchiveLoadError(ArchiveBrowserError.copyLimits.localizedDescription)
            return
        }
        if item.size > Self.nestedArchiveConfirmationLimit {
            guard !isQuitting else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("archive.nested.largeTitle", item.name)
            alert.informativeText = L10n.string(
                "archive.nested.largeMessage",
                FileEntry.formattedSize(Int64(clamping: item.size)),
                FileEntry.formattedSize(Int64(clamping: Self.nestedArchiveConfirmationLimit))
            )
            alert.addButton(withTitle: L10n.string("archive.nested.open"))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }
        }
        panel.enterNestedArchive(item: item, temporaryRoot: nestedArchiveDirectory)
    }

    private func openArchiveMemberInViewer(_ item: ArchiveItem, in panel: PanelModel, browser: ArchiveBrowserModel) {
        guard var loader = browser.viewerLoader(for: item) else { return }
        if let copy = panel.nestedArchiveCopy(for: browser.archiveURL) {
            loader.sourceLease = NestedArchiveLease(copy)
        }
        let displayBase = panel.currentArchiveRootDisplayURL ?? browser.archiveURL
        let entry = FileEntry(remoteURL: displayBase.appendingPathComponent(loader.memberPath),
                              name: item.name, isDirectory: false, size: Int64(clamping: item.size), modified: nil)
        let viewer = ContentViewerModel(entry: entry, loader: loader)
        viewer.observeArchive(in: panel, browser: browser)
        viewers.append(viewer)
        viewer.startLoading()
    }
    func createArchive() {
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(writeDeniedMessage(active))
            return
        }
        let sources: [URL]
        do {
            sources = try requireSelection()
        } catch {
            presentError(error.localizedDescription)
            return
        }
        let sourcePanel = activePanel

        let preferences = ArchiveCreationPreferences(defaults: sessionDefaults)
        let initialFormat = preferences.format
        let initialLevel = preferences.level(for: initialFormat)

        let savePanel = NSSavePanel()
        savePanel.title = L10n.string("archive.create.title")
        savePanel.message = L10n.string("archive.create.message")
        savePanel.directoryURL = active.directory
        savePanel.nameFieldStringValue = ArchiveCreationNaming.defaultName(for: sources, format: initialFormat)
        savePanel.allowedContentTypes = [UTType(filenameExtension: initialFormat.fileExtension) ?? .data]
        savePanel.isExtensionHidden = false
        savePanel.allowsOtherFileTypes = false
        let formatAccessory = ArchiveFormatSavePanelAccessory(
            panel: savePanel,
            initialFormat: initialFormat,
            initialLevel: initialLevel
        )
        savePanel.accessoryView = formatAccessory.view
        let collisionValidator = ArchiveSavePanelValidator(formatAccessory: formatAccessory)
        savePanel.delegate = collisionValidator
        guard savePanel.runModal() == .OK, let destination = savePanel.url else { return }

        let format = formatAccessory.format
        let level = formatAccessory.level
        preferences.save(format: format, level: level)
        let matchingDestination = ArchiveCreationNaming.destinationURL(destination, matching: format)

        startCreateArchive(
            sources: sources,
            format: format,
            level: level,
            destination: matchingDestination,
            panelID: sourcePanel
        )
    }

    func extractArchiveFromPanel(_ archive: URL, source: PanelID, chooseDestination: Bool, otherPanel: Bool) {
        extractArchivesFromPanel([archive], source: source, chooseDestination: chooseDestination, otherPanel: otherPanel)
    }

    /// Extracts the selected archives of a panel, or the archive open in it, after one confirmation.
    func extractArchivesFromPanel(_ archives: [URL], source: PanelID, chooseDestination: Bool, otherPanel: Bool) {
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        let sourcePanel = panel(source)
        if sourcePanel.isBrowsingArchive {
            // "Extract All" of an open archive, whatever its extension (#180 "Open as Archive").
            guard archives.count == 1,
                  let browser = sourcePanel.archiveBrowser, !browser.isLoading, browser.errorMessage == nil,
                  browser.archiveURL.standardizedFileURL == archives[0].standardizedFileURL else {
                presentError(L10n.string("error.selectArchive"))
                return
            }
        } else {
            do {
                let selected = try sourcePanel.validatedSelectedURLs().map(\.standardizedFileURL)
                let eligible = FileContextMenuEligibility.extractableArchiveURLs(
                    for: sourcePanel.selectedEntries, isRemoteReadOnly: sourcePanel.isRemoteReadOnly,
                    isBrowsingArchive: sourcePanel.isBrowsingArchive).map(\.standardizedFileURL)
                let requested = archives.map(\.standardizedFileURL)
                guard !requested.isEmpty, eligible.count == selected.count, Set(eligible) == Set(selected),
                      Set(requested) == Set(selected), requested.count == selected.count else {
                    presentError(L10n.string("error.selectArchive"))
                    return
                }
            } catch {
                presentError(error.localizedDescription)
                return
            }
        }
        let destinationPanel = otherPanel ? panel(source == .left ? .right : .left) : sourcePanel
        guard !sourcePanel.isRemoteReadOnly, !destinationPanel.isRemoteReadOnly,
              !destinationPanel.isBrowsingArchive, !destinationPanel.isLoading else {
            presentError(L10n.string("archive.extract.destinationUnavailable"))
            return
        }
        if otherPanel { endQuickViewForOtherPanelTarget() }
        var destination = destinationPanel.directory
        if chooseDestination {
            guard let chosen = chooseArchiveDestination(destination) else { return }
            destination = chosen
        }
        guard confirmWholeArchiveExtraction(archives, destination: destination) else { return }
        // An archive open in the panel was already unlocked; its password serves this one extraction too.
        var passwords: [URL: ArchivePassword] = [:]
        if let browser = sourcePanel.archiveBrowser, let password = browser.archivePassword {
            for archive in archives where browser.archiveURL.standardizedFileURL == archive.standardizedFileURL {
                passwords[archive.standardizedFileURL] = password
            }
        }
        startExtractArchives(archives, destination: destination, panelID: source, allowArchiveSource: true,
                             offerDestinationRecovery: true, passwords: passwords)
    }

    func extractArchiveSelection() {
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(writeDeniedMessage(active))
            return
        }
        let selectedURLs: [URL]
        do {
            selectedURLs = try active.validatedSelectedURLs()
        } catch {
            presentError(error.localizedDescription)
            return
        }
        let sourcePanel = activePanel
        // "Extract Archive…" keeps accepting any selected file, because the reader detects the
        // format by content (.iso, .deb, ZIP-based documents). The context menu offers only the
        // extensions that `ArchiveIndex.isBrowsableExtension` enters.
        guard !selectedURLs.isEmpty, !active.isBrowsingArchive, active.selectedEntries.allSatisfy({ !$0.isDirectory }) else {
            presentError(L10n.string("error.selectArchive"))
            return
        }

        guard let destination = chooseArchiveDestination(active.directory),
              confirmWholeArchiveExtraction(selectedURLs, destination: destination) else { return }

        startExtractArchives(selectedURLs, destination: destination, panelID: sourcePanel, offerDestinationRecovery: true)
    }

    /// The text of the one confirmation before a whole-archive extraction: the destination, the
    /// first 20 archives, and that the extraction cannot be undone. There is no Undo for it (#196).
    static func archiveExtractionConfirmation(_ archives: [URL], destination: URL) -> String {
        var names = archives.prefix(20).map(\.lastPathComponent).joined(separator: "\n")
        if archives.count > 20 { names += "\n" + L10n.string("archive.extract.confirmMore", archives.count - 20) }
        return L10n.string("archive.extract.confirm", destination.path, names) + "\n\n" + L10n.string("archive.extract.irreversible")
    }

    private func confirmWholeArchiveExtraction(_ archives: [URL], destination: URL) -> Bool {
        let alert = NSAlert()
        alert.messageText = archives.count == 1 ? L10n.string("archive.extract.confirmTitle")
            : L10n.string("archive.extract.confirmTitleMany", archives.count)
        alert.informativeText = Self.archiveExtractionConfirmation(archives, destination: destination)
        alert.addButton(withTitle: L10n.string("toolbar.extract"))
        alert.addButton(withTitle: L10n.string("dialog.cancel"))
        return Self.presentPrompt(alert) == .alertFirstButtonReturn
    }
    func startCreateArchive(
        sources: [URL],
        format: ArchiveFormat,
        level: ArchiveCompressionLevel = .normal,
        destination: URL,
        panelID: PanelID? = nil
    ) {
        let panelID = panelID ?? activePanel
        guard guardMutationAvailable() else { return }
        guard !panel(panelID).isRemoteReadOnly, !panel(panelID).isBrowsingArchive else {
            presentError(writeDeniedMessage(panel(panelID)))
            return
        }
        guard !sources.isEmpty else {
            presentError(FileManagerError.noSelection.localizedDescription)
            return
        }

        let id = UUID()
        mutationState = MutationState(
            id: id,
            progress: MutationProgress(
                kind: .archiveCreate,
                completed: 0,
                total: sources.count
            )
        )
        activeMutationFootprint = FileMutationFootprint(sources + [destination])
        let service = archiveService
        startArchiveTask(id: id) { progress in
            _ = try await service.createArchive(
                sources,
                format: format,
                level: level,
                destination: destination,
                progress: progress
            )
        }
    }

    // Testable/centralized equivalent of the open panel completion path.
    func startExtractArchive(
        archive: URL,
        destination: URL,
        panelID: PanelID? = nil,
        allowArchiveSource: Bool = false,
        offerDestinationRecovery: Bool = false,
        password: ArchivePassword? = nil
    ) {
        startExtractArchives([archive], destination: destination, panelID: panelID, allowArchiveSource: allowArchiveSource,
                             offerDestinationRecovery: offerDestinationRecovery,
                             passwords: password.map { [archive.standardizedFileURL: $0] } ?? [:])
    }

    /// Extracts whole archives one after another in one operation, each into its own folder when
    /// it has two or more top-level items (#196). Cancel or a failure stops at the current archive, whose
    /// output is rolled back; the archives before it stay extracted. `passwords` are by standardized
    /// URL and serve only their own archive. Nothing typed for one archive is used for another.
    func startExtractArchives(
        _ archives: [URL],
        destination: URL,
        panelID: PanelID? = nil,
        allowArchiveSource: Bool = false,
        offerDestinationRecovery: Bool = false,
        passwords: [URL: ArchivePassword] = [:]
    ) {
        let panelID = panelID ?? activePanel
        guard guardMutationAvailable(), !archives.isEmpty else { return }
        guard !panel(panelID).isRemoteReadOnly, (allowArchiveSource || !panel(panelID).isBrowsingArchive) else {
            presentError(writeDeniedMessage(panel(panelID)))
            return
        }

        // Every archive is bound to the file it was when the operation started.
        let identities: [ArchiveIndex.SourceIdentity]
        do {
            identities = try archives.map { try ArchiveIndex.identity(of: $0) }
        } catch { presentError(error.localizedDescription); return }

        let id = UUID()
        retainNestedArchiveCopies(for: archives, id: id)
        let isBatch = archives.count > 1
        mutationState = MutationState(
            id: id,
            progress: MutationProgress(kind: .archiveExtract, completed: 0, total: isBatch ? archives.count : nil)
        )
        activeMutationFootprint = FileMutationFootprint(archives + [destination])
        let service = archiveService
        archiveTask = Task { @MainActor [weak self] in
            defer { self?.releaseNestedArchiveCopies(id: id) }
            await self?.runWholeArchiveExtractions(id: id, archives: archives, identities: identities, destination: destination,
                                                   service: service, passwords: passwords,
                                                   offerDestinationRecovery: offerDestinationRecovery)
        }
    }

    private func runWholeArchiveExtractions(id: UUID, archives: [URL], identities: [ArchiveIndex.SourceIdentity], destination: URL,
                                            service: any ArchiveService, passwords: [URL: ArchivePassword],
                                            offerDestinationRecovery: Bool) async {
        let isBatch = archives.count > 1
        let total = archives.count
        let report: ArchiveProgressHandler = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.updateArchiveProgress(progress, id: id)
            }
        }
        var extracted = 0
        var targets = [destination]
        var batchCreatedFolders: [String: ArchiveExtractedFolder] = [:]
        let names = archives.map(\.lastPathComponent).joined(separator: ", ")
        do {
            for index in archives.indices {
                let archive = archives[index]
                // A batch shows its progress by archives, with the bytes of the current one.
                let progress: ArchiveProgressHandler
                if isBatch {
                    progress = { update in
                        report(ArchiveProgress(completedItems: index, totalItems: total, operation: .extracting,
                                               completedBytes: update.completedBytes))
                    }
                } else {
                    progress = report
                }
                var target = destination
                while true {
                    do {
                        let result = try await Self.extractWholeArchive(
                            archive,
                            to: target,
                            identity: identities[index],
                            service: service,
                            password: passwords[archive.standardizedFileURL],
                            batchCreatedFolders: Array(batchCreatedFolders.values),
                            progress: progress
                        )
                        for folder in result.createdFolders {
                            batchCreatedFolders[folder.url.path] = folder
                        }
                        break
                    } catch {
                        // The destination chosen here serves this archive only. Cancel stops the rest.
                        // A cancelled operation or a quitting app asks nothing and reports the collision.
                        guard offerDestinationRecovery, !Task.isCancelled, !isQuitting, isArchiveDestinationCollision(error) else {
                            throw error
                        }
                        try Task.checkCancellation()
                        guard let chosen = archiveCollisionDestination(error, destination: target) else {
                            throw ArchiveServiceError.cancelled
                        }
                        try Task.checkCancellation()
                        target = chosen
                        targets.append(chosen)
                        activeMutationFootprint = FileMutationFootprint(archives + targets)
                    }
                }
                extracted += 1
                if isBatch { report(ArchiveProgress(completedItems: extracted, totalItems: total, operation: .extracting)) }
            }
            completeMutation(id: id, paths: names + " → " + destination.path, shortPaths: names + " → " + destination.lastPathComponent)
        } catch {
            if !isBatch {
                completeMutation(id: id, error: error, paths: names + " → " + destination.path,
                                 shortPaths: names + " → " + destination.lastPathComponent)
            } else if CompletedTransferOutcome.resolve(error: error, isCancelling: false) == .cancelled {
                let summary = L10n.string("archive.extract.batchCancelled", extracted, total)
                completeMutation(id: id, error: ArchiveServiceError.cancelled, paths: summary)
                if extracted > 0 { presentError(summary) }
            } else {
                completeMutation(id: id, error: ArchiveBatchFailure(
                    extracted: extracted, total: total, archiveName: archives[extracted].lastPathComponent, cause: error))
            }
        }
    }

    /// Extracts one whole archive, asking for expansion approval and a password as often as needed.
    /// Each answer restarts the extraction; a failed attempt has already removed its staging.
    nonisolated private static func extractWholeArchive(
        _ archive: URL, to destination: URL, identity: ArchiveIndex.SourceIdentity, service: any ArchiveService,
        password initialPassword: ArchivePassword?, batchCreatedFolders: [ArchiveExtractedFolder] = [],
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult {
        var expansionApproved = false
        var password = initialPassword
        let layout: ArchiveExtractionLayout = batchCreatedFolders.isEmpty
            ? .ownFolder : .ownFolderInBatch(batchCreatedFolders)
        while true {
            do {
                guard try ArchiveIndex.identity(of: archive) == identity else { throw ArchiveBrowserError.sourceChanged }
                let attempt: any ArchiveService = expansionApproved || password != nil
                    ? SystemArchiveService(expansionApproved: expansionApproved, password: password) : service
                return try await attempt.extractArchive(archive, to: destination, layout: layout, progress: progress)
            } catch ArchiveBrowserError.expansionConfirmationRequired {
                try Task.checkCancellation()
                let approved = await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = L10n.string("archive.expansion.warning")
                    alert.informativeText = archive.lastPathComponent
                    alert.addButton(withTitle: L10n.string("archive.expansion.continue"))
                    alert.addButton(withTitle: L10n.string("dialog.cancel"))
                    return Self.presentPrompt(alert) == .alertFirstButtonReturn
                }
                guard approved else { throw ArchiveServiceError.cancelled }
                try Task.checkCancellation()
                expansionApproved = true
            } catch let error as ArchiveBrowserError where error.asksForPassword {
                try Task.checkCancellation()
                let name = archive.lastPathComponent
                let entered = await MainActor.run {
                    Self.promptArchivePassword(archiveName: name, incorrect: error == .incorrectPassword)
                }
                guard let entered else { throw ArchiveServiceError.cancelled }
                try Task.checkCancellation()
                password = entered
            }
        }
    }

    /// Asks for the password of an encrypted ZIP in a secure field. Returns nil when cancelled;
    /// the typed text is not kept anywhere else.
    static func promptArchivePassword(
        archiveName: String,
        incorrect: Bool,
        actionTitleKey: String = "toolbar.extract",
        messageKey: String = "archive.password.message"
    ) -> ArchivePassword? {
        while true {
            let alert = NSAlert()
            alert.messageText = L10n.string(incorrect ? "archive.error.incorrectPassword" : "archive.error.passwordRequired")
            alert.informativeText = L10n.string(messageKey, archiveName)
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.placeholderString = L10n.string("archive.password.field")
            field.setAccessibilityLabel(L10n.string("archive.password.field"))
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: L10n.string(actionTitleKey))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            guard presentPrompt(alert) == .alertFirstButtonReturn else { return nil }
            // An empty field asks again rather than starting an attempt that cannot succeed.
            if let password = ArchivePassword(field.stringValue) { return password }
        }
    }

    // MARK: - Test Archive (#221)

    /// Why Test Archive is disabled for `panel`, or `nil` when enabled. Reads loaded panel state only.
    func archiveTestUnavailableReason(in panel: PanelModel) -> String? {
        if hasBlockingModalPresentation { return L10n.string("archive.test.unavailable.modal") }
        if !guardMutationAvailable() { return L10n.string("archive.test.unavailable.busy") }
        if panel.isRemoteReadOnly || panel.isFTPRemote || panel.isSFTPRemote {
            return L10n.string("archive.test.unavailable.remote")
        }
        if panel.isBrowsingArchive {
            if let browser = panel.archiveBrowser, !browser.isLoading, browser.errorMessage == nil,
               !panel.isExtractingNestedArchive, browser.archiveURL.isFileURL {
                return nil
            }
            return L10n.string("archive.test.unavailable.selection")
        }
        let entries = panel.selectedEntries
        guard !entries.isEmpty else { return L10n.string("archive.test.unavailable.selection") }
        let eligible = FileContextMenuEligibility.extractableArchiveURLs(
            for: entries, isRemoteReadOnly: panel.isRemoteReadOnly, isBrowsingArchive: panel.isBrowsingArchive)
        guard eligible.count == entries.count else {
            return L10n.string("archive.test.unavailable.archivesOnly")
        }
        return nil
    }

    func testArchiveSelection(in panel: PanelModel, panelID: PanelID? = nil) {
        let resolvedPanelID = panelID ?? (panel.id == leftPanel.id ? .left : .right)
        if let reason = archiveTestUnavailableReason(in: panel) {
            presentError(reason)
            return
        }
        if panel.isBrowsingArchive {
            guard let browser = panel.archiveBrowser, !browser.isLoading, browser.errorMessage == nil else { return }
            testArchivesFromPanel([browser.archiveURL], source: resolvedPanelID)
            return
        }
        let archives = FileContextMenuEligibility.extractableArchiveURLs(
            for: panel.selectedEntries, isRemoteReadOnly: panel.isRemoteReadOnly, isBrowsingArchive: panel.isBrowsingArchive)
        guard !archives.isEmpty else {
            presentError(L10n.string("archive.test.unavailable.selection"))
            return
        }
        testArchivesFromPanel(archives, source: resolvedPanelID)
    }

    /// Tests the selected archives of a local panel, or the archive open in an archive panel.
    func testArchivesFromPanel(_ archives: [URL], source: PanelID) {
        guard !hasBlockingModalPresentation else {
            presentError(L10n.string("archive.test.unavailable.modal"))
            return
        }
        guard guardMutationAvailable() else {
            presentError(L10n.string("archive.test.unavailable.busy"))
            return
        }
        let sourcePanel = panel(source)
        guard !sourcePanel.isRemoteReadOnly, !sourcePanel.isFTPRemote, !sourcePanel.isSFTPRemote else {
            presentError(L10n.string("archive.test.unavailable.remote"))
            return
        }
        if sourcePanel.isBrowsingArchive {
            guard archives.count == 1,
                  let browser = sourcePanel.archiveBrowser, !browser.isLoading, browser.errorMessage == nil,
                  browser.archiveURL.standardizedFileURL == archives[0].standardizedFileURL else {
                presentError(L10n.string("archive.test.unavailable.selection"))
                return
            }
        } else {
            do {
                let selected = try sourcePanel.validatedSelectedURLs().map(\.standardizedFileURL)
                let eligible = FileContextMenuEligibility.extractableArchiveURLs(
                    for: sourcePanel.selectedEntries, isRemoteReadOnly: sourcePanel.isRemoteReadOnly,
                    isBrowsingArchive: sourcePanel.isBrowsingArchive).map(\.standardizedFileURL)
                let requested = archives.map(\.standardizedFileURL)
                guard !requested.isEmpty, eligible.count == selected.count, Set(eligible) == Set(selected),
                      Set(requested) == Set(selected), requested.count == selected.count else {
                    presentError(L10n.string("archive.test.unavailable.archivesOnly"))
                    return
                }
            } catch {
                presentError(error.localizedDescription)
                return
            }
        }
        var passwords: [URL: ArchivePassword] = [:]
        if let browser = sourcePanel.archiveBrowser, let password = browser.archivePassword {
            for archive in archives where browser.archiveURL.standardizedFileURL == archive.standardizedFileURL {
                passwords[archive.standardizedFileURL] = password
            }
        }
        startTestArchives(archives, panelID: source, allowArchiveSource: true, passwords: passwords)
    }

    /// Verifies one or more archives in a single cancellable Transfers operation without writing
    /// anything to disk. In a batch, a per-archive failure (damaged, unsupported, declined password
    /// or expansion prompt) is recorded for that archive and testing continues with the remaining ones.
    func startTestArchives(
        _ archives: [URL],
        panelID: PanelID? = nil,
        allowArchiveSource: Bool = false,
        passwords: [URL: ArchivePassword] = [:]
    ) {
        let panelID = panelID ?? activePanel
        guard guardMutationAvailable(), !archives.isEmpty else { return }
        guard !panel(panelID).isRemoteReadOnly, (allowArchiveSource || !panel(panelID).isBrowsingArchive) else {
            presentError(L10n.string("archive.test.unavailable.remote"))
            return
        }

        let identities: [Result<ArchiveIndex.SourceIdentity, Error>] = archives.map { archive in
            Result { try ArchiveIndex.identity(of: archive) }
        }
        let id = UUID()
        retainNestedArchiveCopies(for: archives, id: id)
        let isBatch = archives.count > 1
        mutationState = MutationState(
            id: id,
            progress: MutationProgress(kind: .archiveTest, completed: 0, total: isBatch ? archives.count : nil)
        )
        activeMutationFootprint = FileMutationFootprint(archives)
        let service = archiveService
        archiveTask = Task { @MainActor [weak self] in
            defer { self?.releaseNestedArchiveCopies(id: id) }
            await self?.runArchiveTests(
                id: id,
                archives: archives,
                identities: identities,
                service: service,
                passwords: passwords
            )
        }
    }

    private func runArchiveTests(
        id: UUID,
        archives: [URL],
        identities: [Result<ArchiveIndex.SourceIdentity, Error>],
        service: any ArchiveService,
        passwords: [URL: ArchivePassword]
    ) async {
        let isBatch = archives.count > 1
        let total = archives.count
        let report: ArchiveProgressHandler = { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.updateArchiveProgress(progress, id: id)
            }
        }
        var reports: [ArchiveTestEntryReport] = []
        reports.reserveCapacity(total)

        for index in archives.indices {
            if Task.isCancelled {
                let summary = Self.archiveTestCancellationSummary(reports: reports, total: total)
                completeMutation(id: id, error: ArchiveServiceError.cancelled, paths: summary)
                return
            }
            let archive = archives[index]
            let progress: ArchiveProgressHandler
            if isBatch {
                progress = { update in
                    report(ArchiveProgress(completedItems: index, totalItems: total, operation: .testing,
                                           completedBytes: update.completedBytes))
                }
            } else {
                progress = report
            }
            do {
                let outcome = try await Self.testSingleArchive(
                    archive,
                    startIdentity: identities[index],
                    service: service,
                    password: passwords[archive.standardizedFileURL],
                    progress: progress
                )
                reports.append(ArchiveTestEntryReport(archiveName: archive.lastPathComponent, outcome: outcome))
            } catch {
                if CompletedTransferOutcome.resolve(error: error, isCancelling: false) == .cancelled || Task.isCancelled {
                    let summary = Self.archiveTestCancellationSummary(reports: reports, total: total)
                    completeMutation(id: id, error: ArchiveServiceError.cancelled, paths: summary)
                    return
                }
                let outcome = Self.classifyTestFailure(error)
                reports.append(ArchiveTestEntryReport(archiveName: archive.lastPathComponent, outcome: outcome))
            }
            if isBatch {
                report(ArchiveProgress(completedItems: reports.count, totalItems: total, operation: .testing))
            }
        }

        if Task.isCancelled {
            let summary = Self.archiveTestCancellationSummary(reports: reports, total: total)
            completeMutation(id: id, error: ArchiveServiceError.cancelled, paths: summary)
            return
        }
        if reports.allSatisfy(\.isOK) {
            let lines = reports.map { $0.formattedLine() }.joined(separator: "\n")
            completeMutation(id: id, paths: lines, shortPaths: lines)
        } else {
            completeMutation(id: id, error: ArchiveTestSummaryError(reports: reports))
        }
    }

    private static func archiveTestCancellationSummary(reports: [ArchiveTestEntryReport], total: Int) -> String {
        var lines = reports.map { $0.formattedLine() }
        if total > 1 {
            lines.append(L10n.string("archive.test.batchCancelled", Int64(reports.count), Int64(total)))
        }
        return lines.joined(separator: "\n")
    }

    /// Tests one archive off the main actor, handling expansion confirmation and password prompts
    /// identically to extraction. Declining a prompt skips only this archive; cancelling the task
    /// throws `ArchiveServiceError.cancelled` so the batch stops.
    nonisolated private static func testSingleArchive(
        _ archive: URL,
        startIdentity: Result<ArchiveIndex.SourceIdentity, Error>,
        service: any ArchiveService,
        password initialPassword: ArchivePassword?,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveTestEntryOutcome {
        let identity: ArchiveIndex.SourceIdentity
        switch startIdentity {
        case .success(let captured): identity = captured
        case .failure(let error): return classifyTestFailure(error)
        }
        var expansionApproved = false
        var password = initialPassword
        while true {
            do {
                try Task.checkCancellation()
                guard try ArchiveIndex.identity(of: archive) == identity else {
                    return .failed(reason: ArchiveTestError.archiveChanged.localizedDescription)
                }
                let attempt: any ArchiveService = expansionApproved || password != nil
                    ? SystemArchiveService(expansionApproved: expansionApproved, password: password) : service
                let result = try await attempt.testArchive(archive, progress: progress)
                return .ok(itemCount: result.itemCount, bytes: result.bytes)
            } catch ArchiveBrowserError.expansionConfirmationRequired {
                try Task.checkCancellation()
                let approved = await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = L10n.string("archive.expansion.warning")
                    alert.informativeText = archive.lastPathComponent
                    alert.addButton(withTitle: L10n.string("archive.expansion.continue"))
                    alert.addButton(withTitle: L10n.string("dialog.cancel"))
                    return Self.presentPrompt(alert) == .alertFirstButtonReturn
                }
                try Task.checkCancellation()
                guard approved else {
                    return .skipped(reason: L10n.string("archive.test.skipped.expansion"))
                }
                expansionApproved = true
            } catch let error as ArchiveBrowserError where error.asksForPassword {
                try Task.checkCancellation()
                let name = archive.lastPathComponent
                let entered = await MainActor.run {
                    Self.promptArchivePassword(
                        archiveName: name,
                        incorrect: error == .incorrectPassword,
                        actionTitleKey: "archive.test.passwordAction",
                        messageKey: "archive.test.passwordMessage"
                    )
                }
                try Task.checkCancellation()
                guard let entered else {
                    return .skipped(reason: L10n.string("archive.test.skipped.password"))
                }
                password = entered
            } catch {
                if CompletedTransferOutcome.resolve(error: error, isCancelling: false) == .cancelled || Task.isCancelled {
                    throw ArchiveServiceError.cancelled
                }
                return classifyTestFailure(error)
            }
        }
    }

    nonisolated static func classifyTestFailure(_ error: Error, locale: Locale = .current) -> ArchiveTestEntryOutcome {
        switch error {
        case ArchiveTestError.unsupportedFormat(let detail):
            let reason = detail.isEmpty ? L10n.string("archive.test.error.unsupportedFormat", locale: locale) : detail
            return .unsupported(reason: reason)
        case ArchiveBrowserError.unsupportedCompression,
             ArchiveBrowserError.decoderMemoryLimit,
             ArchiveBrowserError.encryptionUnsupported:
            return .unsupported(reason: error.localizedDescription)
        case ArchiveTestError.damagedEntry(let path, let detail):
            let reason = detail.isEmpty ? L10n.string("archive.test.error.damaged", locale: locale) : detail
            return .damaged(memberPath: path, reason: reason)
        case ArchiveTestError.damagedArchive(let detail):
            let reason = detail.isEmpty
                ? L10n.string("archive.test.error.damaged", locale: locale)
                : ArchiveTestError.localizedDetail(detail, locale: locale)
            return .damaged(memberPath: nil, reason: reason)
        case ArchiveServiceError.entrySizeMismatch(let path):
            return .damaged(memberPath: path, reason: L10n.string("archive.error.entrySizeMismatch", locale: locale, path))
        case ArchiveServiceError.unreadableEntry(let path, let detail):
            return .damaged(memberPath: path, reason: detail.isEmpty ? error.localizedDescription : detail)
        case ArchiveServiceError.unreadableArchive(let detail):
            return .damaged(memberPath: nil, reason: detail.isEmpty ? error.localizedDescription : detail)
        default:
            return .failed(reason: error.localizedDescription)
        }
    }
    private func startArchiveTask(
        id: UUID,
        onFailure: (@MainActor (Error) -> Void)? = nil,
        operation: @escaping @Sendable (ArchiveProgressHandler?) async throws -> Void
    ) {
        archiveTask = Task { @MainActor [weak self] in
            let progressHandler: ArchiveProgressHandler = { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.updateArchiveProgress(progress, id: id)
                }
            }

            do {
                try await operation(progressHandler)
                self?.completeMutation(id: id)
            } catch {
                self?.completeMutation(id: id, error: error)
                onFailure?(error)
            }
        }
    }
    private func updateArchiveProgress(_ progress: ArchiveProgress, id: UUID) {
        guard var current = mutationState, current.id == id else { return }
        let kind: MutationKind
        switch progress.operation {
        case .creating: kind = .archiveCreate
        case .extracting: kind = .archiveExtract
        case .testing: kind = .archiveTest
        }
        guard current.progress.kind == kind else { return }
        current.progress = MutationProgress(
            kind: kind,
            completed: progress.completedItems,
            total: progress.totalItems,
            completedBytes: progress.completedBytes.map { Int64(clamping: $0) },
            totalBytes: progress.totalBytes.map { Int64(clamping: $0) }
        )
        mutationState = current
    }
}

/// A batch of whole-archive extractions that stopped at a failed archive. The ones before it stay
/// extracted; the failed one was rolled back by the service.
struct ArchiveBatchFailure: LocalizedError {
    let extracted: Int
    let total: Int
    let archiveName: String
    let cause: Error

    var errorDescription: String? {
        L10n.string("archive.extract.batchFailed", extracted, total, archiveName, cause.localizedDescription)
    }
}

enum ArchiveTestEntryOutcome: Equatable, Sendable {
    case ok(itemCount: Int, bytes: UInt64)
    case damaged(memberPath: String?, reason: String)
    case unsupported(reason: String)
    case skipped(reason: String)
    case failed(reason: String)
}

struct ArchiveTestEntryReport: Equatable, Sendable {
    let archiveName: String
    let outcome: ArchiveTestEntryOutcome

    var isOK: Bool {
        if case .ok = outcome { return true }
        return false
    }

    func formattedLine(locale: Locale = .current) -> String {
        switch outcome {
        case .ok(let itemCount, let bytes):
            let formatted = FileEntry.formattedSize(Int64(clamping: bytes))
            return L10n.string("archive.test.result.ok", locale: locale, archiveName, Int64(itemCount), formatted)
        case .damaged(let memberPath?, let reason):
            return L10n.string("archive.test.result.damagedMember", locale: locale, archiveName, memberPath, reason)
        case .damaged(nil, let reason):
            return L10n.string("archive.test.result.damaged", locale: locale, archiveName, reason)
        case .unsupported(let reason):
            return L10n.string("archive.test.result.unsupported", locale: locale, archiveName, reason)
        case .skipped(let reason):
            return L10n.string("archive.test.result.skipped", locale: locale, archiveName, reason)
        case .failed(let reason):
            return L10n.string("archive.test.result.failed", locale: locale, archiveName, reason)
        }
    }
}

/// Summary error for a Test Archive run where one or more archives were not OK.
struct ArchiveTestSummaryError: LocalizedError {
    let reports: [ArchiveTestEntryReport]

    var errorDescription: String? {
        reports.map { $0.formattedLine() }.joined(separator: "\n")
    }
}

extension ArchiveSelectionExtractionPlan {
    /// The selected items: the members none of whose folders is also a member.
    var selectedRoots: [String] {
        let members = Set(paths)
        return paths.filter { path in
            var folder = path.split(separator: "/").dropLast()
            while !folder.isEmpty {
                if members.contains(folder.joined(separator: "/")) { return false }
                folder = folder.dropLast()
            }
            return true
        }
    }

    /// The Transfers row's full paths: the archive, the selected members and the destination (#243).
    var transferPaths: String {
        archive.path + ": " + selectedRoots.joined(separator: ", ") + " → " + destination.path
    }

    /// The Transfers row's short form: the archive, the item or how many, and the destination folder (#243).
    var transferSummary: String {
        let roots = selectedRoots
        let items = roots.count == 1
            ? (roots[0].split(separator: "/").last.map(String.init) ?? roots[0])
            : L10n.string("status.items", roots.count)
        return archive.lastPathComponent + ": " + items + " → " + destination.lastPathComponent
    }
}
