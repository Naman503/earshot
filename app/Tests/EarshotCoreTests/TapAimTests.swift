import CoreGraphics
@testable import EarshotCore
import XCTest

/// Taps beside the text, with the sizes from Claude's window in the log.
final class TapAimTests: XCTestCase {
    private let line = CGRect(x: 624, y: 440, width: 561, height: 22)

    func testMarginTapMeansTheLineLevelWithIt() {
        // 27 December, 19:52: 133 px left of the text, which read the screen instead.
        let tap = CGPoint(x: 490, y: 454)
        XCTAssertNotNil(TapAim.distance(to: line, from: tap, inColumn: true))
        let below = line.offsetBy(dx: 0, dy: 26)
        XCTAssertLessThan(TapAim.distance(to: line, from: tap, inColumn: true)!, TapAim.distance(to: below, from: tap, inColumn: true)!)
    }

    func testBeingLevelBeatsBeingClose() {
        // An indented line at the pointer's height, and one further out just below.
        let tap = CGPoint(x: 490, y: 454)
        let indented = line.offsetBy(dx: 24, dy: 0), out = line.offsetBy(dx: 0, dy: 34)
        XCTAssertLessThan(TapAim.distance(to: indented, from: tap, inColumn: true)!, TapAim.distance(to: out, from: tap, inColumn: true)!)
    }

    func testRightOfAShortLine() {
        let short = CGRect(x: 624, y: 440, width: 90, height: 22)
        for (x, gap) in [(1000.0, 15.0), (1300, 23)] {
            let tap = CGPoint(x: x, y: 450), below = CGRect(x: 624, y: 450 + gap, width: 561, height: 22)
            XCTAssertLessThan(TapAim.distance(to: short, from: tap, inColumn: true)!, TapAim.distance(to: below, from: tap, inColumn: true)!)
        }
    }

    func testTooFarMeansNothing() {
        XCTAssertNil(TapAim.distance(to: line, from: CGPoint(x: 200, y: 450), inColumn: true))
        XCTAssertNil(TapAim.distance(to: line, from: CGPoint(x: 490, y: 500), inColumn: true))
        // On a whole page only a line close by counts: a sidebar may be nearer.
        XCTAssertNil(TapAim.distance(to: line, from: CGPoint(x: 490, y: 450), inColumn: false))
        XCTAssertNotNil(TapAim.distance(to: line, from: CGPoint(x: 540, y: 450), inColumn: false))
    }
}
