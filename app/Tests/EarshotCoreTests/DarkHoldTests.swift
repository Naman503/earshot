import XCTest
@testable import EarshotCore

final class DarkHoldTests: XCTestCase {
    private func dark(from b: Float) -> DarkHold {
        var h = DarkHold()
        h.set(true)
        XCTAssertEqual(h.look(b), 0)
        for _ in 0..<6 { XCTAssertNil(h.look(0)) }
        return h
    }

    /// Off, and only done once the screen is seen lit.
    private func assertComesBack(_ h: DarkHold, to b: Float, from now: Float = 0, file: StaticString = #filePath, line: UInt = #line) {
        var h = h
        h.set(false)
        XCTAssertEqual(h.look(now), b, file: file, line: line)
        XCTAssertFalse(h.idle, file: file, line: line)
        XCTAssertNil(h.look(b), file: file, line: line)
        XCTAssertTrue(h.idle, file: file, line: line)
    }

    func testStaysDarkAndComesBack() {
        var h = dark(from: 0.7)
        XCTAssertEqual(h.look(0.2), 0, "turned up by the light sensor")
        assertComesBack(h, to: 0.7)
        assertComesBack(h, to: 0.7, from: 0.03)   // turned up a little just before the end
    }

    func testDimmedByAnotherAppThatFadesBackInMuchLater() {
        var h = DarkHold()
        h.set(true)
        for _ in 0..<20 { XCTAssertNil(h.look(0)) }
        XCTAssertEqual(h.look(0.3), 0)
        XCTAssertEqual(h.look(0.8), 0)
        assertComesBack(h, to: 0.8)
    }

    func testDarkBeforeAndNeverSeenLitIsLeftToWhoeverDidIt() {
        var h = DarkHold()
        h.set(true)
        _ = h.look(0)
        h.set(false)
        XCTAssertNil(h.look(0))
        XCTAssertTrue(h.idle)
    }

    func testASleepingScreenIsTriedAgain() {
        var h = dark(from: 0.7)
        h.set(false)
        XCTAssertEqual(h.look(0), 0.7)
        XCTAssertEqual(h.look(0), 0.7)
        XCTAssertNil(h.look(nil))
        XCTAssertEqual(h.look(0), 0.7)
        XCTAssertNil(h.look(0.7))
        XCTAssertTrue(h.idle)
    }

    func testPrivateAgainBeforeTheLidOpened() {
        var h = dark(from: 0.7)
        h.set(false)
        XCTAssertNil(h.look(nil))
        h.set(true)
        XCTAssertEqual(h.look(0.2), 0)
        assertComesBack(h, to: 0.7)
    }

    func testAfterACrash() {
        var h = DarkHold(saved: 0.8)
        XCTAssertEqual(h.look(0), 0.8)
        XCTAssertNil(h.look(0.8))
        XCTAssertTrue(h.idle)
        // Turned up by hand meanwhile: that stands.
        h = DarkHold(saved: 0.8)
        XCTAssertNil(h.look(0.3))
        XCTAssertTrue(h.idle)
    }
}
