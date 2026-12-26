import XCTest
@testable import EarshotCore

final class PhoneLinkWireTests: XCTestCase {
    func testFramesRoundTripAcrossSplitReads() throws {
        let a = PhoneLinkWire.json("W", ["pos": 4800, "x": 10])
        let samples: [Float] = [0, 0.5, -1, 2]
        let b = samples.withUnsafeBufferPointer { PhoneLinkWire.audio(position: 96000, samples: $0) }
        let all = a + b
        var parser = PhoneLinkWire.Parser()
        var got: [(type: Character, payload: Data)] = []
        // One byte at a time: frames only come out once complete.
        for byte in all { got += try parser.feed(Data([byte])) }
        XCTAssertEqual(got.map(\.type), ["W", "A"])
        let obj = try JSONSerialization.jsonObject(with: got[0].payload) as? [String: Any]
        XCTAssertEqual(obj?["pos"] as? Int, 4800)
        let audio = got[1].payload
        XCTAssertEqual(audio.prefix(8).reduce(0) { ($0 << 8) | Int64($1) }, 96000)
        let pcm = audio.dropFirst(8).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)).map { Int16(littleEndian: $0) } }
        XCTAssertEqual(pcm, [0, 16384, -32767, 32767])  // 0.5 rounds up; 2 is clipped
    }

    func testMicrophoneIsLaidOutLikeTheVoice() throws {
        let samples: [Float] = [0, 0.5, -1]
        let voice = samples.withUnsafeBufferPointer { PhoneLinkWire.audio(position: 77, samples: $0) }
        let mic = PhoneLinkWire.microphone(position: 77, pcm: Data(voice.dropFirst(5 + 8)))
        XCTAssertEqual(mic.first, Character("L").asciiValue)
        XCTAssertEqual(mic.dropFirst(), voice.dropFirst())
    }

    func testOversizedFrameIsRefused() {
        var parser = PhoneLinkWire.Parser()
        let bad = Data([0x41, 0x7F, 0xFF, 0xFF, 0xFF])
        XCTAssertThrowsError(try parser.feed(bad))
    }

    func testRustDeskPeersOnlyTailscale() {
        let out = """
        p10810
        f10
        n100.100.19.114:21118->100.95.162.61:35493
        f11
        n192.168.1.5:21118->192.168.1.9:4000
        f12
        n[::ffff:100.100.19.114]:21118->[::ffff:100.87.47.6]:5000
        f13
        n100.100.19.114:52000->1.2.3.4:443
        f14
        n100.100.19.114:53000->100.70.1.1:21116
        """
        XCTAssertEqual(PhoneLinkWire.rustDeskPeers(lsofOutput: out), ["100.95.162.61", "100.87.47.6"])
    }

    func testTailscaleRange() {
        XCTAssertTrue(PhoneLinkWire.isTailscale("100.64.0.1"))
        XCTAssertTrue(PhoneLinkWire.isTailscale("100.127.255.255"))
        XCTAssertFalse(PhoneLinkWire.isTailscale("100.128.0.1"))
        XCTAssertFalse(PhoneLinkWire.isTailscale("10.0.0.1"))
        XCTAssertFalse(PhoneLinkWire.isTailscale("100.95.162"))
    }
}
