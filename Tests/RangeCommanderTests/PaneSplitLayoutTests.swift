import AppKit
import SwiftUI
import XCTest
@testable import RangeCommander

@MainActor
final class PaneSplitLayoutTests: XCTestCase {
    func testDefaultSplitDividesAvailableWidthEqually() {
        let layout = PaneSplitLayout.resolve(totalWidth: 1200, ratio: PaneSplitLayout.defaultRatio)
        XCTAssertEqual(layout.dividerWidth, PaneSplitLayout.dividerWidth)
        XCTAssertEqual(layout.leftWidth, 595)
        XCTAssertEqual(layout.rightWidth, 595)
        XCTAssertEqual(layout.leftWidth + layout.dividerWidth + layout.rightWidth, 1200)
        XCTAssertEqual(layout.effectiveRatio, 0.5, accuracy: 0.001)
    }

    func testCustomRatioRoundTripsAfterDragRelease() {
        let totalWidth: CGFloat = 1176
        let draggedLeft: CGFloat = 390
        let savedRatio = PaneSplitLayout.ratio(forLeftWidth: draggedLeft, totalWidth: totalWidth)
        let resolved = PaneSplitLayout.resolve(totalWidth: totalWidth, ratio: savedRatio)
        XCTAssertEqual(resolved.leftWidth, draggedLeft)
        XCTAssertEqual(resolved.rightWidth, totalWidth - PaneSplitLayout.dividerWidth - draggedLeft)
        XCTAssertEqual(resolved.leftWidth + resolved.dividerWidth + resolved.rightWidth, totalWidth)
    }

    func testMinimumWidthClampsBothPanes() {
        let totalWidth: CGFloat = 1000
        let leftTooSmall = PaneSplitLayout.resolve(totalWidth: totalWidth, ratio: 0.05)
        XCTAssertEqual(leftTooSmall.leftWidth, PaneSplitLayout.minPaneWidth)
        XCTAssertEqual(leftTooSmall.rightWidth, totalWidth - PaneSplitLayout.dividerWidth - PaneSplitLayout.minPaneWidth)

        let rightTooSmall = PaneSplitLayout.resolve(totalWidth: totalWidth, ratio: 0.95)
        XCTAssertEqual(rightTooSmall.rightWidth, PaneSplitLayout.minPaneWidth)
        XCTAssertEqual(rightTooSmall.leftWidth, totalWidth - PaneSplitLayout.dividerWidth - PaneSplitLayout.minPaneWidth)

        let clampedRatio = PaneSplitLayout.ratio(forLeftWidth: 40, totalWidth: totalWidth)
        let resolvedFromClamped = PaneSplitLayout.resolve(totalWidth: totalWidth, ratio: clampedRatio)
        XCTAssertEqual(resolvedFromClamped.leftWidth, PaneSplitLayout.minPaneWidth)
    }

    func testWindowResizePreservesProportionAndClampsWhenShrunk() {
        let wideRatio = PaneSplitLayout.ratio(forLeftWidth: 320, totalWidth: 1610) // 320 / 1600 = 0.20
        XCTAssertEqual(wideRatio, 0.20, accuracy: 0.0001)

        // Shrinking to 960pt (available 950pt): 20% would be 190pt < 280pt, so left clamps to minPaneWidth.
        let narrow = PaneSplitLayout.resolve(totalWidth: 960, ratio: wideRatio)
        XCTAssertEqual(narrow.leftWidth, PaneSplitLayout.minPaneWidth)
        XCTAssertEqual(narrow.rightWidth, 950 - PaneSplitLayout.minPaneWidth)

        // Widening back to 1610pt restores the stored 20/80 ratio.
        let restored = PaneSplitLayout.resolve(totalWidth: 1610, ratio: wideRatio)
        XCTAssertEqual(restored.leftWidth, 320)
        XCTAssertEqual(restored.rightWidth, 1280)
    }

    func testContainerNarrowerThanTwoMinimumsSplitsCleanlyWithoutOverflow() {
        let layout = PaneSplitLayout.resolve(totalWidth: 410, ratio: 0.2)
        XCTAssertEqual(layout.leftWidth, 200)
        XCTAssertEqual(layout.rightWidth, 200)
        XCTAssertEqual(layout.leftWidth + layout.dividerWidth + layout.rightWidth, 410)
    }

    func testInvalidStoredRatiosFallBackSafely() {
        for invalid in [Double.nan, .infinity, -.infinity] {
            let layout = PaneSplitLayout.resolve(totalWidth: 1010, ratio: invalid)
            XCTAssertEqual(layout.leftWidth, 500)
            XCTAssertEqual(layout.rightWidth, 500)
        }
        let negative = PaneSplitLayout.resolve(totalWidth: 1010, ratio: -3.0)
        XCTAssertEqual(negative.leftWidth, PaneSplitLayout.minPaneWidth)
        let huge = PaneSplitLayout.resolve(totalWidth: 1010, ratio: 9.0)
        XCTAssertEqual(huge.rightWidth, PaneSplitLayout.minPaneWidth)
    }

    func testDualPaneSplitViewKeepsWidthsStableAcrossStateAndTabUpdates() {
        final class SplitProbeState: ObservableObject {
            @Published var ratio: Double = 0.35
            @Published var capacityTick: Int = 0
            @Published var leftTabID = UUID()
            @Published var rightTabID = UUID()
        }

        struct WidthReporter: NSViewRepresentable {
            let onWidth: (CGFloat) -> Void
            func makeNSView(context: Context) -> WidthProbeNSView {
                let view = WidthProbeNSView()
                view.onWidth = onWidth
                return view
            }
            func updateNSView(_ nsView: WidthProbeNSView, context: Context) {
                nsView.onWidth = onWidth
                nsView.report()
            }
        }

        final class WidthProbeNSView: NSView {
            var onWidth: ((CGFloat) -> Void)?
            override func layout() {
                super.layout()
                report()
            }
            func report() {
                if bounds.width > 0 { onWidth?(bounds.width) }
            }
        }

        struct HostView: View {
            @ObservedObject var state: SplitProbeState
            let onLeftWidth: (CGFloat) -> Void
            let onRightWidth: (CGFloat) -> Void

            var body: some View {
                DualPaneSplitView(ratio: $state.ratio) {
                    VStack(spacing: 0) {
                        Text("Capacity \(state.capacityTick)")
                        WidthReporter(onWidth: onLeftWidth)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .id(state.leftTabID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } right: {
                    VStack(spacing: 0) {
                        Text("Capacity \(state.capacityTick)")
                        WidthReporter(onWidth: onRightWidth)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .id(state.rightTabID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }

        let state = SplitProbeState()
        var measuredLeft: CGFloat = 0
        var measuredRight: CGFloat = 0

        let hosting = NSHostingView(rootView: HostView(
            state: state,
            onLeftWidth: { measuredLeft = $0 },
            onRightWidth: { measuredRight = $0 }
        ))
        hosting.frame = NSRect(x: 0, y: 0, width: 1010, height: 600)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let expected = PaneSplitLayout.resolve(totalWidth: 1010, ratio: 0.35)
        XCTAssertEqual(measuredLeft, expected.leftWidth, accuracy: 1.0)
        XCTAssertEqual(measuredRight, expected.rightWidth, accuracy: 1.0)

        // Simulate periodic capacity refresh and tab switches in both panes.
        state.capacityTick += 1
        state.leftTabID = UUID()
        state.rightTabID = UUID()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(measuredLeft, expected.leftWidth, accuracy: 1.0)
        XCTAssertEqual(measuredRight, expected.rightWidth, accuracy: 1.0)

        // Simulate window resize and verify proportional update.
        hosting.frame = NSRect(x: 0, y: 0, width: 1410, height: 600)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let expectedResized = PaneSplitLayout.resolve(totalWidth: 1410, ratio: 0.35)
        XCTAssertEqual(measuredLeft, expectedResized.leftWidth, accuracy: 1.0)
        XCTAssertEqual(measuredRight, expectedResized.rightWidth, accuracy: 1.0)
    }

    func testDividerStaysDraggableWhenPaneContentIsWiderThanItsPane() throws {
        final class RatioState: ObservableObject {
            @Published var ratio = 0.5
        }
        // A plain view has no drag source, so this test can never start a system drag.
        struct WideContent: NSViewRepresentable {
            func makeNSView(context: Context) -> NSView { NSView() }
            func updateNSView(_ nsView: NSView, context: Context) {}
        }
        struct HostView: View {
            @ObservedObject var state: RatioState
            var body: some View {
                DualPaneSplitView(ratio: $state.ratio) {
                    WideContent().frame(minWidth: 700, maxHeight: .infinity)
                } right: {
                    WideContent().frame(minWidth: 700, maxHeight: .infinity)
                }
            }
        }

        let state = RatioState()
        let hosting = NSHostingView(rootView: HostView(state: state))
        hosting.sizingOptions = []
        let window = makeWindow(content: hosting, width: 1010)
        defer { close(window) }

        // The second drag grabs the divider again after it has been moved.
        for translation in [CGFloat(150), -300] {
            let start = PaneSplitLayout.resolve(totalWidth: 1010, ratio: state.ratio)
            let x = start.leftWidth + start.dividerWidth / 2
            guard hitView(in: hosting, x: x) === hosting else {
                return XCTFail("The divider at \(x) is covered by pane content")
            }
            try drag(in: window, from: x, by: translation)
            XCTAssertEqual(
                PaneSplitLayout.resolve(totalWidth: 1010, ratio: state.ratio).leftWidth,
                start.leftWidth + translation, accuracy: 1
            )
        }
    }

    func testLongFolderNameDoesNotWidenPaneOverDivider() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RCPaneWidth-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("A folder name that is much longer than a narrow pane")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try isolatedTestDefaults().defaults
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(folder.path, forKey: "RangeCommander.panel.left.path")
        defaults.set(folder.path, forKey: "RangeCommander.panel.right.path")

        for ratio in [0.2, 0.5, 0.8] {
            defaults.set(ratio, forKey: PaneSplitLayout.storageKey)
            let model = AppModel(userDefaults: defaults)
            let hosting = NSHostingView(rootView: MainView().environment(model).defaultAppStorage(defaults))
            hosting.sizingOptions = []
            let window = makeWindow(content: hosting, width: 1200)
            defer { close(window) }
            try await waitUntil("both file tables") { self.fileTables(in: hosting).count == 2 }

            // MainView insets the split view by 12 points on each side.
            let layout = PaneSplitLayout.resolve(totalWidth: 1200 - 24, ratio: ratio)
            let divider = 12 + layout.leftWidth ... 12 + layout.leftWidth + layout.dividerWidth
            let frames = fileTables(in: hosting).map { $0.convert($0.bounds, to: nil) }.sorted { $0.midX < $1.midX }
            XCTAssertGreaterThanOrEqual(frames[0].minX, 12, "ratio \(ratio)")
            XCTAssertLessThanOrEqual(frames[0].maxX, divider.lowerBound, "ratio \(ratio)")
            XCTAssertGreaterThanOrEqual(frames[1].minX, divider.upperBound, "ratio \(ratio)")
            XCTAssertLessThanOrEqual(frames[1].maxX, 1200 - 12, "ratio \(ratio)")
        }
    }

    private func makeWindow(content: NSView, width: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        // SwiftUI gestures need a key window; a non-activating panel can become key
        // when swift test runs in the background.
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.setContentSize(NSSize(width: width, height: 700))
        window.makeKeyAndOrderFront(nil)
        content.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        return window
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func hitView(in hosting: NSView, x: CGFloat) -> NSView? {
        hosting.superview?.hitTest(NSPoint(x: x, y: 350))
    }

    private func fileTables(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView, scroll.documentView is FileTableView.ContextFileTableView {
            return [scroll]
        }
        return view.subviews.flatMap { fileTables(in: $0) }
    }

    private func drag(in window: NSWindow, from x: CGFloat, by translation: CGFloat) throws {
        func send(_ type: NSEvent.EventType, _ x: CGFloat) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: 350), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            )))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        try send(.leftMouseDown, x)
        for step in 1...5 { try send(.leftMouseDragged, x + translation * CGFloat(step) / 5) }
        try send(.leftMouseUp, x + translation)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    }
}
