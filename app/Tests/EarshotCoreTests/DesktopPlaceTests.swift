import XCTest
@testable import EarshotCore

final class DesktopPlaceTests: XCTestCase {
    private func display(_ name: String, now: Int, _ ids: [Int]) -> [String: Any] {
        ["Display Identifier": name, "Current Space": ["ManagedSpaceID": now],
         "Spaces": ids.map { ["ManagedSpaceID": $0] }]
    }

    func testCountsFromTheLeft() {
        let one = [display("A", now: 17, [6, 16, 17, 802])]
        XCTAssertEqual(DesktopPlace(displays: one, display: "A"), DesktopPlace(at: 2, count: 4))
        // Displays that share desktops are listed once, under another name.
        XCTAssertEqual(DesktopPlace(displays: one, display: nil), DesktopPlace(at: 2, count: 4))
    }

    func testUsesTheDisplayWithThePointer() {
        let two = [display("A", now: 1, [1, 2]), display("B", now: 5, [3, 4, 5])]
        XCTAssertEqual(DesktopPlace(displays: two, display: "B"), DesktopPlace(at: 2, count: 3))
        XCTAssertNil(DesktopPlace(displays: two, display: nil))
        XCTAssertNil(DesktopPlace(displays: two, display: "C"))
    }

    func testUnclearIsNil() {
        XCTAssertNil(DesktopPlace(displays: [], display: "A"))
        XCTAssertNil(DesktopPlace(displays: [display("A", now: 9, [1, 2])], display: "A"))
    }
}
