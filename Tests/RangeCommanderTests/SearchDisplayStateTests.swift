import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

final class SearchDisplayStateTests: XCTestCase {
    func testEmptyTitlesDistinguishCancellationFailureAndCompletion() {
        XCTAssertEqual(SearchDisplayState.cancelled.emptyTitleKey, "search.cancelled")
        XCTAssertEqual(SearchDisplayState.failed.emptyTitleKey, "search.failed")
        XCTAssertEqual(SearchDisplayState.completed.emptyTitleKey, "search.notFound")
        XCTAssertEqual(SearchDisplayState.running.emptyTitleKey, "search.empty.running")
        XCTAssertEqual(SearchDisplayState.idle.emptyTitleKey, "search.empty.title")
    }
}
