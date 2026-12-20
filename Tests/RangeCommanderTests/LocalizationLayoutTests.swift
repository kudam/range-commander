import SwiftUI
import XCTest
@testable import RangeCommander

final class LocalizationLayoutTests: XCTestCase {
    private struct Pane: View {
        @Environment(\.layoutDirection) var direction
        let color: Color

        var body: some View {
            direction == .rightToLeft ? color : Color.black
        }
    }

    @MainActor
    func testPhysicalPaneOrderPreservesRTLContent() throws {
        let split = DualPaneSplitView(ratio: .constant(0.5)) {
            Pane(color: .red)
        } right: {
            Pane(color: .blue)
        }
        .frame(width: 800, height: 100)
        .environment(\.layoutDirection, .rightToLeft)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: split).cgImage))
        let left = try XCTUnwrap(bitmap.colorAt(x: 100, y: 50))
        let right = try XCTUnwrap(bitmap.colorAt(x: 700, y: 50))
        XCTAssertGreaterThan(left.redComponent, left.blueComponent)
        XCTAssertGreaterThan(right.blueComponent, right.redComponent)
    }

    func testToolbarAccessoryStaysClearOfWindowButtonsOnEitherSide() {
        typealias Coordinator = TitlebarToolbarInstaller.Coordinator
        let onLeft = [20, 40, 60].map { CGRect(x: $0, y: 0, width: 14, height: 16) }
        XCTAssertEqual(Coordinator.accessoryWidth(windowWidth: 1000, buttonFrames: onLeft, buttonsOnRight: false), 910)

        // A right-to-left session mirrors the buttons to the right edge. Measuring
        // from the left edge there left the accessory 4 points wide.
        let onRight = [926, 946, 966].map { CGRect(x: $0, y: 0, width: 14, height: 16) }
        XCTAssertEqual(Coordinator.accessoryWidth(windowWidth: 1000, buttonFrames: onRight, buttonsOnRight: true), 910)
        XCTAssertEqual(Coordinator.accessoryWidth(windowWidth: 80, buttonFrames: onRight, buttonsOnRight: false), 0)
        XCTAssertEqual(Coordinator.accessoryWidth(windowWidth: 1000, buttonFrames: [], buttonsOnRight: true), 984)
    }
}
