import XCTest
@testable import RangeCommander

@MainActor
final class SharedCapacityStoreTests: XCTestCase {
    func testPanelsOnSameVolumeReadSharedUpdates() {
        let store = SharedCapacityStore()
        let leftVolume = "/"
        let rightVolume = "/"
        store.update("first", for: leftVolume)
        XCTAssertEqual(store.values[rightVolume], "first")
        store.update("second", for: rightVolume)
        XCTAssertEqual(store.values[leftVolume], "second")
        store.update("other", for: "/Volumes/Other")
        XCTAssertEqual(store.values[leftVolume], "second")
    }
}
