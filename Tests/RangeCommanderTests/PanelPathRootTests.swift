import XCTest
@testable import RangeCommander

final class PanelPathRootTests: XCTestCase {
    func testMountedVolumeRootAndRegularPath() {
        XCTAssertEqual(PanelPathRoot.local(for: "/Volumes/RangeCommanderFixture/Media").path, "/Volumes/RangeCommanderFixture")
        XCTAssertEqual(PanelPathRoot.local(for: "/Volumes/RangeCommanderFixture/Media").title, "RangeCommanderFixture")
        XCTAssertEqual(PanelPathRoot.local(for: "/Users/example").path, "/")
        XCTAssertEqual(PanelPathRoot.local(for: "/Volumes").path, "/")
    }

    func testStartupVolumeUsesItsRealNameAndFallsBackOnlyWithoutOne() {
        // The name is injected, so the result never depends on this Mac's volume name.
        XCTAssertEqual(PanelPathRoot.local(for: "/Users/example", startupVolumeName: "Fixture SSD").title, "Fixture SSD")
        XCTAssertEqual(PanelPathRoot.local(for: "/", startupVolumeName: "Fixture SSD").title, "Fixture SSD")
        XCTAssertEqual(PanelPathRoot.local(for: "/Volumes/Other/Media", startupVolumeName: "Fixture SSD").title, "Other")

        XCTAssertEqual(PanelPathRoot.startupVolumeName(name: "Fixture SSD", localizedName: "Lokalizovaný"), "Fixture SSD")
        XCTAssertEqual(PanelPathRoot.startupVolumeName(name: nil, localizedName: "Lokalizovaný"), "Lokalizovaný")
        XCTAssertEqual(PanelPathRoot.startupVolumeName(name: "", localizedName: ""), "Macintosh HD")
        XCTAssertEqual(PanelPathRoot.startupVolumeName(name: nil, localizedName: nil), "Macintosh HD")

        // The volume bar names the startup volume the same way when its own lookup failed.
        let root = LocalVolumeCandidate(url: URL(fileURLWithPath: "/"), name: nil, isLocal: true, availability: .unavailable)
        let named = LocalVolumeCandidate(url: URL(fileURLWithPath: "/"), name: "Data", isLocal: true)
        XCTAssertEqual(LocalVolumeCatalog.catalog([root], startupVolumeName: "Fixture SSD").first?.name, "Fixture SSD")
        XCTAssertEqual(LocalVolumeCatalog.catalog([named], startupVolumeName: "Fixture SSD").first?.name, "Data")
    }
}
