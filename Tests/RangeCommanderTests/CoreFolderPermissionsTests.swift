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
    func testPassiveBookmarkRestoreNeverResolvesRemoteOrUnknownVolumes() throws {
        for isLocal in [false, nil] as [Bool?] {
            let defaults = isolatedSessionDefaults()
            let original = try PropertyListEncoder().encode(["/Volumes/OfflineShare": Data([1, 2, 3])])
            defaults.set(original, forKey: "RangeCommander.folderBookmarks.v1")
            var resolves = 0
            var starts = 0
            let store = FolderPermissionStore(
                defaults: defaults,
                startAccessing: { _ in starts += 1; return true },
                bookmarkIsLocal: { _ in isLocal },
                resolveBookmark: { _, _ in
                    resolves += 1
                    throw CocoaError(.fileReadUnknown)
                }
            )
            withExtendedLifetime(store) {
                XCTAssertEqual(resolves, 0)
                XCTAssertEqual(starts, 0)
                let saved = defaults.data(forKey: "RangeCommander.folderBookmarks.v1")
                XCTAssertEqual(try? PropertyListDecoder().decode([String: Data].self, from: saved!),
                               ["/Volumes/OfflineShare": Data([1, 2, 3])])
            }
        }
    }

    func testPassiveLocalBookmarkResolutionCannotMountOrShowUIAndPreservesFailure() throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let bookmarks = [root.path: Data([4, 5, 6])]
        defaults.set(try PropertyListEncoder().encode(bookmarks), forKey: "RangeCommander.folderBookmarks.v1")
        var options: URL.BookmarkResolutionOptions = []
        var starts = 0
        let store = FolderPermissionStore(
            defaults: defaults,
            startAccessing: { _ in starts += 1; return true },
            bookmarkIsLocal: { _ in true },
            resolveBookmark: { _, receivedOptions in
                options = receivedOptions
                throw CocoaError(.fileReadNoSuchFile)
            }
        )
        withExtendedLifetime(store) {
            XCTAssertTrue(options.contains(.withSecurityScope))
            XCTAssertTrue(options.contains(.withoutMounting))
            XCTAssertTrue(options.contains(.withoutUI))
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(try? PropertyListDecoder().decode([String: Data].self,
                           from: defaults.data(forKey: "RangeCommander.folderBookmarks.v1")!), bookmarks)
        }
    }

    func testUnavailableTargetStillRequestsFolderSelection() throws {
        let defaults = isolatedSessionDefaults()
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("not-created", isDirectory: true)
        var options: URL.BookmarkResolutionOptions = []
        var starts = 0
        var selections = 0
        let store = FolderPermissionStore(
            defaults: defaults,
            startAccessing: { _ in starts += 1; return true },
            stopAccessing: { _ in },
            selectFolder: { _, _ in selections += 1; return root },
            resolveBookmark: { _, receivedOptions in
                options = receivedOptions
                return (root, false)
            }
        )
        let result = store.requestAccess(for: target)
        guard case .granted(let grantedRoot) = result else {
            return XCTFail("An unavailable path should still run the explicit folder selection flow")
        }
        XCTAssertEqual(grantedRoot, root.standardizedFileURL)
        XCTAssertEqual(selections, 1)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(options, [.withSecurityScope])
    }

    func testFolderPermissionStoreStopsOnlySuccessfullyStartedScopes() throws {
        let root = try temporaryDirectory()
        let bookmark = Data([1, 2, 3])

        let firstDefaults = try isolatedTestDefaults().defaults
        firstDefaults.set(
            try PropertyListEncoder().encode([root.path: bookmark]),
            forKey: "RangeCommander.folderBookmarks.v1"
        )
        var starts = 0
        var stops = 0
        var store: FolderPermissionStore? = FolderPermissionStore(
            defaults: firstDefaults,
            startAccessing: { _ in
                starts += 1
                return true
            },
            stopAccessing: { _ in
                stops += 1
            },
            bookmarkIsLocal: { _ in true },
            resolveBookmark: { _, _ in (root, false) }
        )
        XCTAssertEqual(starts, 1)
        store = nil
        XCTAssertEqual(stops, 1)

        let secondDefaults = try isolatedTestDefaults().defaults
        secondDefaults.set(
            try PropertyListEncoder().encode([root.path: bookmark]),
            forKey: "RangeCommander.folderBookmarks.v1"
        )
        var failedStarts = 0
        var failedStops = 0
        var deniedStore: FolderPermissionStore? = FolderPermissionStore(
            defaults: secondDefaults,
            startAccessing: { _ in
                failedStarts += 1
                return false
            },
            stopAccessing: { _ in
                failedStops += 1
            },
            bookmarkIsLocal: { _ in true },
            resolveBookmark: { _, _ in (root, false) }
        )
        XCTAssertEqual(failedStarts, 1)
        deniedStore = nil
        XCTAssertEqual(failedStops, 0)
    }
}

extension ArchiveSelectionActionTests {
    func testLocalVolumeCatalogIncludesMountedNetworkVolumes() throws {
        let fixture = try ownedTemporaryDirectory()
        let root = LocalVolumeCandidate(
            url: URL(fileURLWithPath: "/"),
            name: "Macintosh HD",
            isLocal: true
        )
        let smb = LocalVolumeCandidate(
            url: fixture.appendingPathComponent("NAS", isDirectory: true),
            name: "NAS",
            isLocal: false
        )

        let volumes = LocalVolumeCatalog.catalog([smb, root])

        XCTAssertEqual(volumes.map(\.url.path), ["/", fixture.appendingPathComponent("NAS", isDirectory: true).path])
        XCTAssertEqual(volumes.last?.name, "NAS")
    }
    func testLocalVolumePlacesAndEjectEligibility() throws {
        let fixture = try ownedTemporaryDirectory()
        let home = fixture.appendingPathComponent("home", isDirectory: true)
        let cloud = home.appendingPathComponent("Cloud")
        let trash = home.appendingPathComponent(".Trash")
        XCTAssertEqual(LocalVolumeCatalog.places(home: home, cloud: cloud, trash: trash).map(\.url), [home, cloud, trash])
        XCTAssertEqual(LocalVolumeCatalog.places(home: home, cloud: nil, trash: nil).map(\.url), [home])
        let candidates = [
            LocalVolumeCandidate(url: URL(fileURLWithPath: "/"), name: "Root", isLocal: true),
            LocalVolumeCandidate(url: fixture.appendingPathComponent("USB", isDirectory: true), name: "USB", isLocal: true, isRemovable: true),
            LocalVolumeCandidate(url: fixture.appendingPathComponent("NAS", isDirectory: true), name: "NAS", isLocal: false),
            LocalVolumeCandidate(url: fixture.appendingPathComponent("Disk", isDirectory: true), name: "Disk", isLocal: true, isEjectable: true)
        ]
        let volumes = LocalVolumeCatalog.catalog(candidates)
        XCTAssertFalse(volumes.first { $0.name == "Root" }!.canEject)
        for name in ["USB", "NAS", "Disk"] { XCTAssertTrue(volumes.first { $0.name == name }!.canEject) }
    }

    func testLocalVolumeContainmentForEjection() throws {
        let fixture = try ownedTemporaryDirectory()
        let volume = fixture.appendingPathComponent("NAS", isDirectory: true)
        XCTAssertTrue(PanelModel.isInsideVolume(volume, volume: volume))
        XCTAssertTrue(PanelModel.isInsideVolume(volume.appendingPathComponent("folder"), volume: volume))
        XCTAssertFalse(PanelModel.isInsideVolume(fixture.appendingPathComponent("NAS2", isDirectory: true), volume: volume))
    }

}
