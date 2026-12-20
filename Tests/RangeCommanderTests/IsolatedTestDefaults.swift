import Foundation
import XCTest

/// An absolute suite name keeps even delayed cfprefsd writes out of Library/Preferences.
struct IsolatedTestDefaults {
    private let id: UUID
    let directory: URL
    let suiteName: String
    let defaults: UserDefaults

    init() throws {
        let id = UUID()
        self.id = id
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RangeCommanderTestDefaults-\(id.uuidString)", isDirectory: true)
        suiteName = directory.appendingPathComponent("RangeCommanderTests.\(id.uuidString)").path
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CocoaError(.fileWriteUnknown)
        }
        self.defaults = defaults
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func owns(_ candidate: URL) -> Bool {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let name = "RangeCommanderTestDefaults-\(id.uuidString)"
        return candidate.lastPathComponent == name && resolved.lastPathComponent == name
            && resolved.deletingLastPathComponent().path == root.path
    }

    func cleanup() throws {
        guard owns(directory) else { throw CocoaError(.fileWriteNoPermission) }
        defaults.removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        try FileManager.default.removeItem(at: directory)
    }
}

// An asynchronous panel load may persist its tab layout after its test's teardown.
// Recheck only this process's fixtures, never enumerate the temporary directory.
private final class LateDefaultsCleanup: NSObject, XCTestObservation {
    static let shared = LateDefaultsCleanup()
    private let lock = NSLock()
    private var fixtures: [(String, IsolatedTestDefaults)] = []

    private override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func track(_ store: IsolatedTestDefaults, test: String) {
        lock.withLock { fixtures.append((test, store)) }
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        let stores = lock.withLock {
            defer { fixtures.removeAll() }
            return fixtures
        }
        for (test, store) in stores where FileManager.default.fileExists(atPath: store.directory.path) {
            do {
                try store.cleanup()
                print("Cleaned up a late preferences write from \(test)")
            } catch {
                XCTFail("Could not clean up preferences from \(test): \(error)")
            }
        }
    }
}

extension XCTestCase {
    func isolatedTestDefaults() throws -> IsolatedTestDefaults {
        let store = try IsolatedTestDefaults()
        LateDefaultsCleanup.shared.track(store, test: name)
        addTeardownBlock { try store.cleanup() }
        return store
    }
}

final class IsolatedTestDefaultsTests: XCTestCase {
    func testCleanupSurvivesDelayedPreferencesWrite() throws {
        let store = try IsolatedTestDefaults()
        let files = FileManager.default
        let plist = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
            .appendingPathComponent(URL(fileURLWithPath: store.suiteName).lastPathComponent + ".plist")
        XCTAssertFalse(files.fileExists(atPath: plist.path))
        store.defaults.set("saved", forKey: "test")
        XCTAssertTrue(CFPreferencesAppSynchronize(store.suiteName as CFString))
        XCTAssertEqual(UserDefaults(suiteName: store.suiteName)?.string(forKey: "test"), "saved")
        XCTAssertFalse(files.fileExists(atPath: plist.path))
        try store.cleanup()
        for attempt in 0...8 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
            XCTAssertFalse(files.fileExists(atPath: store.directory.path))
            XCTAssertFalse(files.fileExists(atPath: plist.path))
        }
    }

    func testOnlyOwnTemporaryDirectoryQualifies() throws {
        let store = try isolatedTestDefaults()
        let root = FileManager.default.temporaryDirectory
        let name = store.directory.lastPathComponent
        XCTAssertTrue(store.owns(store.directory))
        XCTAssertFalse(store.owns(root.deletingLastPathComponent().appendingPathComponent(name)))
        XCTAssertFalse(store.owns(root.appendingPathComponent("wrong-" + name)))
        XCTAssertFalse(store.owns(root.appendingPathComponent("RangeCommanderTestDefaults-\(UUID().uuidString)")))
    }
}
