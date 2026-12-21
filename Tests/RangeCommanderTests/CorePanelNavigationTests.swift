import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

extension RangeCommanderTests {
    func testDeniedChildNavigationKeepsParentAndNamesPermissionTarget() async throws {
        let root = try temporaryDirectory()
        let denied = root.appendingPathComponent("denied", isDirectory: true)
        try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: false)
        let panel = PanelModel(directory: root)
        panel.load()
        try await waitForPanel(panel)
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(chmod(denied.path, 0), 0)
        defer { _ = chmod(denied.path, 0o700) }
        panel.pathText = denied.path
        panel.navigateFromPath()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, root.standardizedFileURL)
        XCTAssertEqual(panel.pathText, root.standardizedFileURL.path)
        XCTAssertEqual(panel.permissionTarget, denied.standardizedFileURL)
        XCTAssertFalse(panel.needsTrashFullDiskAccess)
        XCTAssertEqual(panel.loadError, L10n.string("navigation.permissionRequiredForPath", denied.path))
        XCTAssertTrue(panel.entries.contains { $0.url == denied })
    }

    func testLocalNavigationFollowsDirectorySymlinksAndDistinguishesFilesFromPermissions() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        let link = root.appendingPathComponent("directory-link", isDirectory: true)
        let regularFile = root.appendingPathComponent("regular-file")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("child".utf8).write(to: target.appendingPathComponent("child.txt"))
        try Data("file".utf8).write(to: regularFile)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let panel = PanelModel(directory: root)
        panel.load()
        try await waitForPanel(panel)
        panel.navigate(to: link)
        try await waitForPanel(panel)

        XCTAssertEqual(panel.directory, link.standardizedFileURL)
        XCTAssertNil(panel.loadError)
        XCTAssertNil(panel.permissionTarget)
        XCTAssertEqual(panel.entries.map(\.name), ["child.txt"])

        panel.navigate(to: regularFile)
        try await waitForPanel(panel)

        XCTAssertEqual(panel.directory, link.standardizedFileURL)
        XCTAssertNil(panel.permissionTarget)
        XCTAssertEqual(panel.loadError, L10n.string("file.error.notDirectory", regularFile.path))
    }

    func testFailedLocalNavigationExplainsTheReasonInTheUILanguage() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let regularFile = root.appendingPathComponent("regular-file")
        try Data("file".utf8).write(to: regularFile)
        let panel = PanelModel(directory: root)
        panel.load()
        try await waitForPanel(panel)

        // A typo in the path field: the folder does not exist.
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        panel.pathText = missing.path
        panel.navigateFromPath()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, root.standardizedFileURL)
        XCTAssertEqual(panel.loadError,
                       L10n.string("navigation.error.openFailed", missing.path, FileManagerError.reason(ENOENT)))

        // A path that continues below a file.
        let belowFile = regularFile.appendingPathComponent("child", isDirectory: true)
        panel.navigate(to: belowFile)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, root.standardizedFileURL)
        XCTAssertEqual(panel.loadError, L10n.string("file.error.notDirectory", belowFile.path))

        // Czech and English reasons, with the English system text kept as the detail.
        let folder = URL(fileURLWithPath: "/Volumes/Fixture/Folder", isDirectory: true)
        let cases: [(Error, Int32)] = [
            (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)), ENOENT),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), EIO),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
                     userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))]), EACCES)
        ]
        for language in ["cs", "en"] {
            let locale = Locale(identifier: language)
            for (error, code) in cases {
                XCTAssertEqual(
                    FileManagerError.navigationMessage(for: error, at: folder, locale: locale),
                    L10n.string("navigation.error.openFailed", locale: locale, folder.path,
                                FileManagerError.reason(code, locale: locale)))
            }
            XCTAssertEqual(
                FileManagerError.navigationMessage(for: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR)),
                                                   at: folder, locale: locale),
                L10n.string("file.error.notDirectory", locale: locale, folder.path))
        }
        XCTAssertTrue(FileManagerError.navigationMessage(
            for: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)), at: folder, locale: Locale(identifier: "cs")
        ).hasPrefix("Složku /Volumes/Fixture/Folder nelze otevřít: disk neodpovídá"))
        // Errors the app already explains keep their own message.
        XCTAssertEqual(FileManagerError.navigationMessage(for: FileSystemWorkError.unavailable, at: folder),
                       FileSystemWorkError.unavailable.localizedDescription)
        XCTAssertEqual(FileManagerError.navigationMessage(for: SMBConnectionError.pathEscapesMount, at: folder),
                       SMBConnectionError.pathEscapesMount.localizedDescription)
    }

    func testPathEntryNavigatesToTemporaryDirectoryAliasesAndKeepsHistoryPaths() async throws {
        let initialDirectory = try temporaryDirectory()
        let panel = PanelModel(directory: initialDirectory)
        panel.load()
        try await waitForPanel(panel)

        for submittedPath in [initialDirectory.path, "/tmp", "/private/tmp"] {
            panel.pathText = submittedPath
            panel.navigateFromPath()
            try await waitForPanel(panel)

            XCTAssertEqual(panel.pathText, submittedPath, "Path-entry alias was not preserved for \(submittedPath)")
            XCTAssertNil(panel.loadError)
            XCTAssertNil(panel.permissionTarget)
        }

        let historyDirectory = try temporaryDirectory()
        let historyPanel = PanelModel(directory: initialDirectory)
        historyPanel.load()
        try await waitForPanel(historyPanel)
        historyPanel.pathText = historyDirectory.path
        historyPanel.navigateFromPath()
        try await waitForPanel(historyPanel)
        XCTAssertEqual(historyPanel.directory.path, historyDirectory.standardizedFileURL.path)
        XCTAssertNil(historyPanel.loadError)

        historyPanel.goBack()
        try await waitForPanel(historyPanel)
        XCTAssertEqual(historyPanel.directory.path, initialDirectory.path)
        XCTAssertNil(historyPanel.loadError)

        historyPanel.goForward()
        try await waitForPanel(historyPanel)
        XCTAssertEqual(historyPanel.directory.path, historyDirectory.standardizedFileURL.path)
        XCTAssertNil(historyPanel.loadError)
    }

    func testHistoryMenuAvailabilityResolvesLocalSymlinksAndRejectsMissingAndLoops() throws {
        let root = try temporaryDirectory().standardizedFileURL
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target")
        let loop = root.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: "loop")
        XCTAssertTrue(HistoryNavigationMenu.existsWithoutFollowingLinks(.directory(link)))
        XCTAssertTrue(HistoryNavigationMenu.existsWithoutFollowingLinks(.directory(root)))
        XCTAssertFalse(HistoryNavigationMenu.existsWithoutFollowingLinks(.directory(root.appendingPathComponent("missing"))))
        XCTAssertFalse(HistoryNavigationMenu.existsWithoutFollowingLinks(.directory(loop)))
    }

    func testOpeningNetworkVolumeWithFullRestoredHistory() async throws {
        let start = try temporaryDirectory()
        let share = try temporaryDirectory()
        try Data("fixture".utf8).write(to: share.appendingPathComponent("marker.txt"))
        let history = (0..<PanelModel.historyLimit).map { start.appendingPathComponent("folder\($0)", isDirectory: true) }
        let panel = PanelModel(directory: start, backHistory: history, forwardHistory: [history[0]])
        try await waitForPanel(panel)

        let store = LocalVolumeStore(loader: LocalVolumeLoader(networkProbe: { _ in }), loadPlaces: { [] })
        let volume = LocalVolume(url: share, name: "Share", isNetwork: true)
        let navigation = try XCTUnwrap(store.open(volume, in: panel))
        await navigation.value
        try await waitForPanel(panel)

        XCTAssertEqual(panel.directory, share)
        XCTAssertEqual(panel.entries.map(\.name), ["marker.txt"])
        XCTAssertEqual(panel.savedLocalBackHistory, history.dropFirst().map(\.path) + [start.path])
        XCTAssertTrue(panel.forwardHistoryMenu.isEmpty)
        panel.goBack()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, start)
        XCTAssertEqual(panel.savedLocalForwardHistory, [share.path])
    }

    func testHistoryJumpTrimsFullDestinationAfterRestore() async throws {
        let start = try temporaryDirectory()
        let target = try temporaryDirectory()
        let intermediate = try temporaryDirectory()
        let full = (0..<PanelModel.historyLimit).map { start.appendingPathComponent("folder\($0)", isDirectory: true) }
        for back in [true, false] {
            let source = [target, intermediate]
            let panel = PanelModel(directory: start, backHistory: back ? source : full,
                                   forwardHistory: back ? full : source)
            try await waitForPanel(panel)
            panel.navigateHistory(back: back, count: 2)
            try await waitForPanel(panel)
            XCTAssertEqual(panel.directory, target)
            let destination = back ? panel.savedLocalForwardHistory : panel.savedLocalBackHistory
            XCTAssertEqual(destination, full.dropFirst(2).map(\.path) + [start.path, intermediate.path])
        }
    }

    func testHistoryMenuJumpPreservesBothDirections() async throws {
        let root = try temporaryDirectory()
        let directories = try (0..<4).map { index in
            let directory = root.appendingPathComponent("folder\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.standardizedFileURL
        }
        let panel = PanelModel(directory: directories[0])
        panel.load()
        try await waitForPanel(panel)
        for directory in directories.dropFirst() {
            panel.navigate(to: directory)
            try await waitForPanel(panel)
        }
        XCTAssertEqual(panel.backHistoryMenu.map(\.path), directories.dropLast().reversed().map(\.path))
        panel.navigateHistory(back: true, count: 3)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.path, directories[0].path)
        XCTAssertEqual(panel.forwardHistoryMenu.map(\.path), directories.dropFirst().map(\.path))
        panel.navigateHistory(back: false, count: 2)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.path, directories[2].path)
        panel.goBack()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.path, directories[1].path)
        panel.goForward()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.path, directories[2].path)
        panel.goForward()
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory.path, directories[3].path)
    }

    func testDirectoryReaderRebasesChildrenUnderSymlinkAlias() throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target", isDirectory: true)
        let alias = root.appendingPathComponent("directory-alias", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data("child".utf8).write(to: target.appendingPathComponent("child.txt"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)

        let entries = try DirectoryReader().read(alias, showHidden: false)

        XCTAssertEqual(entries.map(\.name), ["child.txt"])
        XCTAssertEqual(entries.first?.url.path, alias.appendingPathComponent("child.txt").path)
    }

    func testReadPermissionErrorsRecognizeAccessDeniedAndUnderlyingPOSIXErrors() {
        for code in [EPERM, EACCES] {
            let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            XCTAssertTrue(PanelModel.isReadPermissionError(denied))
            XCTAssertTrue(PanelModel.isReadPermissionError(NSError(
                domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                userInfo: [NSUnderlyingErrorKey: denied]
            )))
        }
        XCTAssertTrue(PanelModel.isReadPermissionError(CocoaError(.fileReadNoPermission)))
        XCTAssertFalse(PanelModel.isReadPermissionError(CocoaError(.fileReadNoSuchFile)))
        XCTAssertFalse(PanelModel.isReadPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
    }

    func testHomeNavigatesOnlyTheActivePanelAndPreservesOtherTabs() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let directory = try temporaryDirectory()
        model.activePanel = .left
        model.leftPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        model.rightPanel.navigate(to: directory)
        try await waitForPanel(model.rightPanel)
        model.activePanel = .right
        model.goHome()
        try await waitForPanel(model.rightPanel)
        XCTAssertEqual(model.rightPanel.directory, FolderPermissionStore.userHomeDirectory.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.directory, directory.standardizedFileURL)
        XCTAssertEqual(model.activePanel, .right)
    }

    func testPanelKeepsCurrentDirectoryWhenNavigationFails() async throws {
        let directory = try temporaryDirectory()
        let panel = PanelModel(directory: directory)
        let missing = directory.appendingPathComponent("does-not-exist", isDirectory: true)

        panel.navigate(to: missing)
        while panel.isLoading {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(panel.directory, directory.standardizedFileURL)
        XCTAssertEqual(panel.pathText, directory.standardizedFileURL.path)
        XCTAssertNotNil(panel.loadError)
    }

    func testSwapPanelsMovesLocationAndHistoryButKeepsTabsFiltersAndActiveSide() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftSibling = model.leftPanel
        let rightSibling = model.rightPanel
        let siblingLocations = [leftSibling.directory, rightSibling.directory]
        model.createTab(in: .left)
        model.createTab(in: .right)
        let left = model.leftPanel
        let right = model.rightPanel
        let leftRoot = try temporaryDirectory()
        let rightRoot = try temporaryDirectory()
        let leftCurrent = leftRoot.appendingPathComponent("left-current", isDirectory: true)
        let rightCurrent = rightRoot.appendingPathComponent("right-current", isDirectory: true)
        let leftFuture = leftRoot.appendingPathComponent("left-future", isDirectory: true)
        let rightFuture = rightRoot.appendingPathComponent("right-future", isDirectory: true)
        for folder in [leftCurrent, rightCurrent, leftFuture, rightFuture] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        for folder in [leftCurrent, rightCurrent] {
            for name in ["alpha.txt", "beta.txt"] {
                try Data(name.utf8).write(to: folder.appendingPathComponent(name))
            }
        }
        for (panel, root, current, future) in [(left, leftRoot, leftCurrent, leftFuture),
                                              (right, rightRoot, rightCurrent, rightFuture)] {
            panel.navigate(to: root)
            try await waitForPanel(panel)
            panel.navigate(to: current)
            try await waitForPanel(panel)
            panel.navigate(to: future)
            try await waitForPanel(panel)
            panel.goBack()
            try await waitForPanel(panel)
            panel.selection = Set(panel.entries.map(\.id))
            panel.openQuickSearch()
        }
        left.quickSearchQuery = "alpha"
        right.quickSearchQuery = "beta"
        left.setSortOrder(for: .size, ascending: false)
        try await waitForPanel(left)
        let leftSort = left.sortOrder
        let rightSort = right.sortOrder
        XCTAssertNotNil(left.quickSearchPreviewID)
        XCTAssertNotNil(right.quickSearchPreviewID)
        model.activate(.right)
        // Activating the other panel can hide the source overlay; preserve its
        // existing visibility exactly, while keeping both filter strings.
        let overlayState = [left.isQuickSearchPresented, right.isQuickSearchPresented]
        let focusRequests = [left.locationFocusResetRequest, right.locationFocusResetRequest]
        XCTAssertTrue(model.canSwapPanels)
        model.swapPanels()

        XCTAssertTrue(model.leftPanel === left)
        XCTAssertTrue(model.rightPanel === right)
        XCTAssertEqual(model.activePanel, .right)
        XCTAssertEqual([left.directory, right.directory], [rightCurrent, leftCurrent])
        XCTAssertEqual([leftSibling.directory, rightSibling.directory], siblingLocations)
        XCTAssertEqual([left.quickSearchQuery, right.quickSearchQuery], ["alpha", "beta"])
        XCTAssertEqual([left.isQuickSearchPresented, right.isQuickSearchPresented], overlayState)
        XCTAssertEqual(left.visibleEntries.map(\.name), ["alpha.txt"])
        XCTAssertEqual(right.visibleEntries.map(\.name), ["beta.txt"])
        XCTAssertTrue(left.selection.isEmpty)
        XCTAssertTrue(right.selection.isEmpty)
        XCTAssertTrue(left.archiveSelection.isEmpty)
        XCTAssertTrue(right.archiveSelection.isEmpty)
        XCTAssertFalse(left.parentRowSelected)
        XCTAssertFalse(right.parentRowSelected)
        XCTAssertNil(left.quickSearchPreviewID)
        XCTAssertNil(right.quickSearchPreviewID)
        XCTAssertNotEqual(left.locationFocusResetRequest, focusRequests[0])
        XCTAssertNotEqual(right.locationFocusResetRequest, focusRequests[1])
        XCTAssertEqual(left.sortOrder, leftSort)
        XCTAssertEqual(right.sortOrder, rightSort)
        XCTAssertTrue(model.active.selectedEntries.isEmpty)
        XCTAssertEqual(model.active.visibleSelectedItemCount, 0)

        left.goForward()
        right.goForward()
        try await waitForPanel(left)
        try await waitForPanel(right)
        XCTAssertEqual([left.directory, right.directory], [rightFuture, leftFuture])
        left.goBack()
        right.goBack()
        try await waitForPanel(left)
        try await waitForPanel(right)
        XCTAssertEqual([left.directory, right.directory], [rightCurrent, leftCurrent])
        left.goBack()
        right.goBack()
        try await waitForPanel(left)
        try await waitForPanel(right)
        XCTAssertEqual([left.directory, right.directory], [rightRoot, leftRoot])
    }

    func testSwapPanelsRejectsUnsupportedStateOnEitherSideWithoutPartialChanges() async throws {
        for side in [PanelID.left, .right] {
            for context in ["remote", "archive", "loading", "unavailable"] {
                let model = AppModel(userDefaults: isolatedSessionDefaults())
                let leftDirectory = try temporaryDirectory()
                let rightDirectory = try temporaryDirectory()
                for directory in [leftDirectory, rightDirectory] {
                    try Data("fixture".utf8).write(to: directory.appendingPathComponent("alpha.txt"))
                }
                let left = model.leftPanel
                let right = model.rightPanel
                left.navigate(to: leftDirectory)
                right.navigate(to: rightDirectory)
                try await waitForPanel(left)
                try await waitForPanel(right)
                let blocked = model.activePanel(for: side)
                switch context {
                case "remote": blocked.attachRemoteReadOnly(at: blocked.directory, label: "Remote fixture")
                case "archive": blocked.enterArchive(at: blocked.directory.appendingPathComponent("missing.zip"))
                case "loading": blocked.load()
                default: blocked.showAccessRequiredError("Unavailable fixture")
                }
                for panel in [left, right] {
                    panel.selection = Set(panel.entries.map(\.id))
                    panel.quickSearchQuery = "alpha"
                }
                let locations = [left.directory, right.directory]
                let paths = [left.pathText, right.pathText]
                let entries = [left.entries, right.entries]
                let selections = [left.selection, right.selection]
                let previews = [left.quickSearchPreviewID, right.quickSearchPreviewID]
                let history = [left.canGoBack, left.canGoForward, right.canGoBack, right.canGoForward]
                XCTAssertFalse(model.canSwapPanels, context)
                XCTAssertNotNil(model.swapPanelsUnavailableReason, context)
                model.swapPanels()
                XCTAssertEqual([left.directory, right.directory], locations, context)
                XCTAssertEqual([left.pathText, right.pathText], paths, context)
                XCTAssertEqual([left.entries, right.entries], entries, context)
                XCTAssertEqual([left.selection, right.selection], selections, context)
                XCTAssertEqual([left.quickSearchPreviewID, right.quickSearchPreviewID], previews, context)
                XCTAssertEqual([left.quickSearchQuery, right.quickSearchQuery], ["alpha", "alpha"], context)
                XCTAssertEqual([left.canGoBack, left.canGoForward, right.canGoBack, right.canGoForward], history, context)
                blocked.cancelLoading()
                blocked.leaveArchive()
                blocked.detachRemote()
                try await waitForPanel(blocked)
            }
        }
    }

    func testSwapPanelsRevalidatesFoldersBeforeChangingEitherLoadedPanel() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let leftDirectory = try temporaryDirectory()
        let rightDirectory = try temporaryDirectory()
        let file = leftDirectory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: file)
        model.leftPanel.navigate(to: leftDirectory)
        model.rightPanel.navigate(to: rightDirectory)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: file).id]
        model.leftPanel.quickSearchQuery = "keep"
        let selection = model.leftPanel.selection
        let preview = model.leftPanel.quickSearchPreviewID
        let history = [model.leftPanel.canGoBack, model.leftPanel.canGoForward,
                       model.rightPanel.canGoBack, model.rightPanel.canGoForward]
        // The previously loaded destination disappeared after the menu enabled.
        try FileManager.default.removeItem(at: rightDirectory)
        model.swapPanels()
        XCTAssertEqual(model.leftPanel.directory, leftDirectory)
        XCTAssertEqual(model.rightPanel.directory, rightDirectory)
        XCTAssertEqual(model.leftPanel.selection, selection)
        XCTAssertEqual(model.leftPanel.quickSearchPreviewID, preview)
        XCTAssertEqual(model.leftPanel.quickSearchQuery, "keep")
        XCTAssertEqual([model.leftPanel.canGoBack, model.leftPanel.canGoForward,
                        model.rightPanel.canGoBack, model.rightPanel.canGoForward], history)
        XCTAssertNotNil(model.errorMessage)
    }

    func testOpenFolderInOtherPanelKeepsSourceAndSiblingTabsAndTargetHistory() async throws {
        for sourceSide in [PanelID.left, .right] {
            let model = AppModel(userDefaults: isolatedSessionDefaults())
            let sourceDirectory = try temporaryDirectory()
            let targetDirectory = try temporaryDirectory()
            let oldDestination = try temporaryDirectory()
            let selectedURL = sourceDirectory.appendingPathComponent("selected.txt")
            try Data("source".utf8).write(to: selectedURL)
            let source = model.activePanel(for: sourceSide)
            source.navigate(to: sourceDirectory)
            try await waitForPanel(source)
            source.selection = [try FileEntry(url: selectedURL).id]
            source.setSortOrder(for: .size, ascending: false)
            try await waitForPanel(source)
            source.quickSearchQuery = "selected"
            let sourceSelection = source.selection
            let sourceSort = source.sortOrder
            let sourceCanGoBack = source.canGoBack
            let sourceCanGoForward = source.canGoForward
            let targetSide: PanelID = sourceSide == .left ? .right : .left
            let sibling = model.activePanel(for: targetSide)
            model.createTab(in: targetSide)
            let target = model.activePanel(for: targetSide)
            target.navigate(to: targetDirectory)
            try await waitForPanel(target)
            target.navigate(to: oldDestination)
            try await waitForPanel(target)
            target.goBack()
            try await waitForPanel(target)
            XCTAssertTrue(target.canGoForward)
            let siblingDirectory = sibling.directory
            model.activate(sourceSide)

            XCTAssertTrue(model.canOpenFolderInOtherPanel)
            model.openFolderInOtherPanel()
            try await waitForPanel(target)
            XCTAssertEqual(model.activePanel, sourceSide)
            XCTAssertTrue(model.active === source)
            XCTAssertTrue(model.inactive === target)
            XCTAssertEqual(source.directory, sourceDirectory.standardizedFileURL)
            XCTAssertEqual(source.selection, sourceSelection)
            XCTAssertEqual(source.sortOrder, sourceSort)
            XCTAssertEqual(source.canGoBack, sourceCanGoBack)
            XCTAssertEqual(source.canGoForward, sourceCanGoForward)
            XCTAssertEqual(source.quickSearchQuery, "selected")
            XCTAssertEqual(sibling.directory, siblingDirectory)
            XCTAssertEqual(target.directory, sourceDirectory.standardizedFileURL)
            XCTAssertFalse(target.canGoForward)
            target.goBack()
            try await waitForPanel(target)
            XCTAssertEqual(target.directory, targetDirectory.standardizedFileURL)
            target.goForward()
            try await waitForPanel(target)
            XCTAssertEqual(target.directory, sourceDirectory.standardizedFileURL)
        }
    }

    func testOpenFolderInOtherPanelUpdatesCopyAndMoveDestination() async throws {
        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(),
                             userDefaults: isolatedSessionDefaults(), fileOperationRunner: runner)
        let destination = try temporaryDirectory()
        let child = destination.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let file = child.appendingPathComponent("file.txt")
        try Data("fixture".utf8).write(to: file)
        model.leftPanel.navigate(to: destination)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.activate(.left)
        model.openFolderInOtherPanel()
        try await waitForPanel(model.rightPanel)
        model.leftPanel.navigate(to: child)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: file).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        XCTAssertEqual(runner.invocations[0].targetDirectory, destination.standardizedFileURL)
        XCTAssertEqual(runner.invocations[0].sources, [file.standardizedFileURL])
        runner.finishNext()
        try await waitForMutationToFinish(model)
        model.leftPanel.selection = [try FileEntry(url: file).id]
        model.moveSelection()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[1].kind, .move)
        XCTAssertEqual(runner.invocations[1].targetDirectory, destination.standardizedFileURL)
        XCTAssertEqual(runner.invocations[1].sources, [file.standardizedFileURL])
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }

    func testOpenFolderInOtherPanelExplainsUnsupportedContextsWithoutNavigation() async throws {
        for blockedSide in [PanelID.left, .right] {
            let model = AppModel(userDefaults: isolatedSessionDefaults())
            let directory = try temporaryDirectory()
            model.leftPanel.navigate(to: directory)
            model.rightPanel.navigate(to: directory)
            try await waitForPanel(model.leftPanel)
            try await waitForPanel(model.rightPanel)
            model.activate(.left)
            let blocked = model.activePanel(for: blockedSide)
            blocked.attachRemoteReadOnly(at: directory, label: "Remote fixture")
            XCTAssertEqual(model.openFolderInOtherPanelUnavailableReason, L10n.string("navigation.otherPanel.remote"))
            XCTAssertFalse(model.canOpenFolderInOtherPanel)
            model.openFolderInOtherPanel()
            XCTAssertEqual(model.leftPanel.directory, directory.standardizedFileURL)
            XCTAssertEqual(model.rightPanel.directory, directory.standardizedFileURL)
            blocked.detachRemote()
            try await waitForPanel(blocked)
            blocked.enterArchive(at: directory.appendingPathComponent("unavailable.zip"))
            // #245: the reason names the panel that really shows the archive.
            let archiveKey = blockedSide == .left ? "navigation.otherPanel.archiveLeft" : "navigation.otherPanel.archiveRight"
            XCTAssertEqual(model.openFolderInOtherPanelUnavailableReason, L10n.string(archiveKey))
            XCTAssertEqual(model.swapPanelsUnavailableReason, L10n.string(archiveKey))
            XCTAssertFalse(model.canOpenFolderInOtherPanel)
            model.openFolderInOtherPanel()
            XCTAssertEqual(model.activePanel, .left)
            XCTAssertEqual(model.rightPanel.directory, directory.standardizedFileURL)
            blocked.leaveArchive()
        }
    }

    func testArchiveReasonNamesTheLeftRightOrBothPanels() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let directory = try temporaryDirectory()
        model.leftPanel.navigate(to: directory)
        model.rightPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.activate(.right)
        let archive = directory.appendingPathComponent("unavailable.zip")

        model.leftPanel.enterArchive(at: archive)
        XCTAssertEqual(model.openFolderInOtherPanelUnavailableReason, L10n.string("navigation.otherPanel.archiveLeft"))
        model.rightPanel.enterArchive(at: archive)
        XCTAssertEqual(model.openFolderInOtherPanelUnavailableReason, L10n.string("navigation.otherPanel.archive"))
        XCTAssertEqual(model.swapPanelsUnavailableReason, L10n.string("navigation.otherPanel.archive"))
        model.leftPanel.leaveArchive()
        XCTAssertEqual(model.openFolderInOtherPanelUnavailableReason, L10n.string("navigation.otherPanel.archiveRight"))
        model.rightPanel.leaveArchive()

        for language in ["cs", "en"] {
            let locale = Locale(identifier: language)
            XCTAssertNotEqual(L10n.string("navigation.otherPanel.archiveLeft", locale: locale),
                              L10n.string("navigation.otherPanel.archive", locale: locale), language)
        }
        XCTAssertTrue(L10n.string("navigation.otherPanel.archiveLeft", locale: Locale(identifier: "cs")).contains("levém panelu"))
        XCTAssertTrue(L10n.string("navigation.otherPanel.archiveRight", locale: Locale(identifier: "en")).contains("right panel"))
    }

    func testPanelNavigationHistoryIsIndependentAndNewPathClearsForwardHistory() async throws {
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = first.appendingPathComponent("second", isDirectory: true)
        let alternative = first.appendingPathComponent("alternative", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alternative, withIntermediateDirectories: false)

        let left = PanelModel(directory: root)
        let right = PanelModel(directory: root)
        try await waitForPanel(left)
        try await waitForPanel(right)

        left.navigate(to: first)
        try await waitForPanel(left)
        left.navigate(to: second)
        try await waitForPanel(left)

        XCTAssertTrue(left.canGoBack)
        XCTAssertFalse(left.canGoForward)
        XCTAssertFalse(right.canGoBack)
        XCTAssertFalse(right.canGoForward)

        left.goBack()
        try await waitForPanel(left)
        XCTAssertEqual(left.directory, first.standardizedFileURL)
        XCTAssertTrue(left.canGoForward)

        left.navigate(to: alternative)
        try await waitForPanel(left)
        XCTAssertEqual(left.directory, alternative.standardizedFileURL)
        XCTAssertFalse(left.canGoForward)

        left.goBack()
        try await waitForPanel(left)
        XCTAssertEqual(left.directory, first.standardizedFileURL)
        left.goForward()
        try await waitForPanel(left)
        XCTAssertEqual(left.directory, alternative.standardizedFileURL)
    }

    func testSMBPanelUsesResolvedContainmentForListingAndNavigation() async throws {
        let root = try temporaryDirectory()
        let inside = root.appendingPathComponent("inside", isDirectory: true)
        let outside = root.deletingLastPathComponent()
            .appendingPathComponent("RangeCommanderSMBPanel-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let escapingLink = root.appendingPathComponent("escaping", isDirectory: true)
        let containedLink = root.appendingPathComponent("contained", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: escapingLink, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: containedLink, withDestinationURL: inside)
        defer { try? FileManager.default.removeItem(at: outside) }

        let panel = PanelModel(directory: root)
        try await waitForPanel(panel)
        panel.attachRemoteReadOnly(at: root, label: "SMB")
        try await waitForPanel(panel)

        XCTAssertFalse(panel.entries.contains { $0.url.lastPathComponent == "escaping" })
        XCTAssertTrue(panel.entries.contains { $0.url.lastPathComponent == "contained" })
        XCTAssertThrowsError(try panel.validatedRemoteURL(escapingLink)) { error in
            XCTAssertEqual(error as? SMBConnectionError, .pathEscapesMount)
        }
        XCTAssertNoThrow(try panel.validatedRemoteURL(containedLink))

        panel.navigate(to: escapingLink)
        XCTAssertEqual(panel.directory, root.standardizedFileURL)
        XCTAssertEqual(panel.loadError, SMBConnectionError.pathEscapesMount.localizedDescription)

        panel.navigate(to: inside)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.directory, inside.standardizedFileURL)
        panel.goBack()
        try await waitForPanel(panel)
        try FileManager.default.removeItem(at: inside)
        try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: outside)
        panel.goForward()
        XCTAssertEqual(panel.directory, root.standardizedFileURL)
        XCTAssertEqual(panel.loadError, SMBConnectionError.pathEscapesMount.localizedDescription)
    }

    @MainActor
    func testActivateAndActivateTabRequestTableFocusWithoutStealingPathFocus() {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        let rightBefore = model.rightPanel.tableFocusRequest
        model.activate(.right)
        XCTAssertEqual(model.activePanel, .right)
        XCTAssertNotEqual(model.rightPanel.tableFocusRequest, rightBefore)

        let leftTab1 = model.activePanel(for: .left)
        model.createTab(in: .left)
        let leftTab1Before = leftTab1.tableFocusRequest
        model.activateTab(leftTab1, in: .left)
        XCTAssertEqual(model.activePanel, .left)
        XCTAssertEqual(model.activePanel(for: .left).id, leftTab1.id)
        XCTAssertNotEqual(leftTab1.tableFocusRequest, leftTab1Before)

        let rightBeforePathFocus = model.rightPanel.tableFocusRequest
        model.pathFieldFocusChanged(true, in: .right)
        XCTAssertEqual(model.activePanel, .right)
        XCTAssertEqual(model.rightPanel.tableFocusRequest, rightBeforePathFocus)

        model.leftPanel.openQuickSearch()
        let leftBeforeQuickSearchSwitch = model.leftPanel.tableFocusRequest
        model.activate(.left)
        XCTAssertEqual(model.leftPanel.tableFocusRequest, leftBeforeQuickSearchSwitch)
    }
}
