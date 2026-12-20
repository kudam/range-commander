import TestTrashGuard
import XCTest

/// Tests inject their own Trash. If one forgot, the guard stops the run instead of using the real Trash.
final class TestTrashGuardTests: XCTestCase {
    func testTheRealTrashIsGuardedInThisTestProcess() {
        XCTAssertTrue(RCTestTrashGuardIsInstalled())
    }
}
