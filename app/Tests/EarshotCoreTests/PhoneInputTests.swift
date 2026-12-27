import XCTest
@testable import EarshotCore

final class PhoneInputTests: XCTestCase {
    private func read(_ s: String) -> PhoneInput? { PhoneInput(json: Data(s.utf8)) }

    func testReadsWhatThePhoneSends() {
        XCTAssertEqual(read(#"{"t":"m","x":0.25,"y":1.5,"ox":0,"oy":0}"#), .move(x: 0.25, y: 1, originX: 0, originY: 0))
        XCTAssertEqual(read(#"{"t":"b","b":"left","d":true,"m":["cmd"]}"#), .button(.left, down: true, [.cmd]))
        XCTAssertEqual(read(#"{"t":"w","x":0,"y":-12,"px":true}"#), .scroll(dx: 0, dy: -12, pixels: true, []))
        XCTAssertEqual(read(#"{"t":"k","c":36,"p":"press"}"#), .key(code: 36, .press, []))
        XCTAssertEqual(read(#"{"t":"s","s":"héllo 👋"}"#), .text("héllo 👋"))
        XCTAssertEqual(read(#"{"t":"d","to":"left"}"#), .desktop(.left))
        XCTAssertEqual(read(#"{"t":"z","by":-0.04}"#), .pinch(-0.04))
        XCTAssertEqual(read(#"{"t":"z","by":9}"#), .pinch(PhoneInput.maxPinch))
        XCTAssertEqual(read(#"{"t":"z","end":true}"#), .pinchEnded)
    }

    func testRefusesAnythingElse() {
        for bad in ["", "[]", "{}", #"{"t":"x"}"#, #"{"t":"m","x":"1","y":0}"#, #"{"t":"b","b":"nose","d":true}"#,
                    #"{"t":"b","b":"left"}"#, #"{"t":"k","c":400,"p":"press"}"#, #"{"t":"k","c":1.5,"p":"press"}"#,
                    #"{"t":"k","c":36,"p":"hold"}"#, #"{"t":"k","c":36,"p":"press","m":["hyper"]}"#,
                    #"{"t":"s","s":""}"#, #"{"t":"z"}"#, #"{"t":"z","by":"1"}"#, #"{"t":"d","to":"moon"}"#] {
            XCTAssertNil(read(bad), bad)
        }
        XCTAssertNil(read(#"{"t":"s","s":""# + String(repeating: "a", count: 4001) + #""}"#))
        XCTAssertEqual(read(#"{"t":"w","x":1e300,"y":-1e300}"#), .scroll(dx: 50, dy: -50, pixels: false, []))
    }

    func testTextPiecesKeepCharactersWhole() {
        let family = "👨‍👩‍👧‍👦"
        let s = String(repeating: "a", count: 18) + family + "b\nc\td"
        let pieces = PhoneInput.pieces(s)
        XCTAssertEqual(pieces, [String(repeating: "a", count: 18), family + "b", "\n", "c", "\t", "d"])
        XCTAssertEqual(pieces.joined(), s)
    }

    func testCodeMatchesThePhones() {
        // The same numbers as EarshotLink.kt works out (SHA-256, key then nonce, first 4 bytes, mod 1000000).
        XCTAssertEqual(PhoneCode.of(Data(repeating: 0, count: 32), nonce: Data(repeating: 1, count: 32)), "258399")
        XCTAssertEqual(PhoneCode.of(Data(0..<32), nonce: Data(repeating: 0, count: 32)), "849444")
    }

    func testFastModePicksASmallPictureThatFitsEveryWindow() {
        func m(_ w: Int, _ h: Int, _ s: Int, _ hz: Double = 60) -> ScreenMode {
            ScreenMode(width: w, height: h, pixelWidth: w * s, pixelHeight: h * s, refresh: hz)
        }
        let now = m(1800, 1169, 2, 120)
        let modes = [now, m(1280, 800, 2), m(1920, 1200, 1), m(2048, 1330, 1, 120), m(2048, 1330, 1), m(2294, 1490, 1), m(1147, 745, 2)]
        XCTAssertEqual(ScreenMode.fast(from: modes, now: now), 4)
        XCTAssertNil(ScreenMode.fast(from: [now, m(1280, 800, 2)], now: now))
        // The middle size: nearest to half the pixels.
        let more = modes + [m(2704, 1756, 1, 120), m(2704, 1756, 1), m(3024, 1964, 1)]
        XCTAssertEqual(ScreenMode.fast(from: more, now: now, half: true), 8)
        XCTAssertEqual(ScreenMode.fast(from: more, now: now), 4)
    }
}
