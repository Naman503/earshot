import XCTest
@testable import EarshotCore

final class VoiceQueueTests: XCTestCase {
    private func add(_ q: VoiceQueue, _ value: Float, _ n: Int, done: (() -> Void)? = nil) {
        [Float](repeating: value, count: n).withUnsafeBufferPointer { q.append($0, done: done) }
    }
    private func render(_ q: VoiceQueue, _ n: Int, at t: Double) -> [Float] {
        var out = [Float](repeating: -1, count: n)
        out.withUnsafeMutableBufferPointer { q.render(into: $0.baseAddress!, frames: n, at: t) }
        return out
    }

    /// The Mac stalled for 2 s: the old player dropped the 2 s that were due.
    func testNothingIsSkippedAfterAStall() {
        let q = VoiceQueue(rate: 100)
        add(q, 1, 50); add(q, 2, 50); add(q, 3, 50)
        q.setPlaying(true)
        XCTAssertEqual(render(q, 50, at: 0), [Float](repeating: 1, count: 50))
        XCTAssertEqual(render(q, 50, at: 2.5), [Float](repeating: 2, count: 50))
        XCTAssertEqual(q.position(at: 1.5), 50)  // stood still meanwhile
        XCTAssertEqual(q.position(at: 2.75), 75)
        XCTAssertEqual(render(q, 50, at: 3), [Float](repeating: 3, count: 50))
    }

    func testAGapDoesntMoveThePlace() {
        let q = VoiceQueue(rate: 100)
        q.setPlaying(true)
        XCTAssertEqual(render(q, 30, at: 0), [Float](repeating: 0, count: 30))
        add(q, 1, 40)
        XCTAssertEqual(render(q, 60, at: 1), [Float](repeating: 1, count: 40) + [Float](repeating: 0, count: 20))
        XCTAssertEqual(q.position(at: 1.5), 40)
        XCTAssertTrue(q.isDry)
        add(q, 2, 10)
        _ = render(q, 10, at: 9)
        XCTAssertEqual(q.position(at: 5), 40)
        XCTAssertEqual(q.position(at: 9.05), 45)
    }

    func testFinishedOnlyOnceHeard() {
        let q = VoiceQueue(rate: 100)
        var said: [Int] = []
        add(q, 1, 50) { said.append(1) }
        add(q, 2, 50) { said.append(2) }
        q.setPlaying(true)
        _ = render(q, 80, at: 0)
        q.takeFinished(at: 0.4).forEach { $0() }
        XCTAssertEqual(said, [])
        q.takeFinished(at: 0.5).forEach { $0() }
        XCTAssertEqual(said, [1])
        XCTAssertEqual(render(q, 30, at: 0.8), [Float](repeating: 2, count: 20) + [Float](repeating: 0, count: 10))
        q.takeFinished(at: 2).forEach { $0() }
        XCTAssertEqual(said, [1, 2])
        XCTAssertTrue(q.isEmpty)
    }

    func testPauseVolumeAndClear() {
        let q = VoiceQueue(rate: 100)
        add(q, 1, 50)
        XCTAssertEqual(render(q, 10, at: 0), [Float](repeating: 0, count: 10))
        q.setVolume(0.5); q.setPlaying(true)
        XCTAssertEqual(render(q, 10, at: 1), [Float](repeating: 0.5, count: 10))
        q.clear()
        XCTAssertEqual(q.position, 0)
        XCTAssertNil(q.position(at: 5))
        XCTAssertEqual(render(q, 10, at: 2), [Float](repeating: 0, count: 10))
        // What the earbuds still play from before the change comes first.
        XCTAssertEqual(q.position(at: 1.75), -25)
    }
}

final class VoicePaceTests: XCTestCase {
    func testStartsAtOnceUnlessTheVoiceIsSlow() {
        var p = VoicePace()
        XCTAssertFalse(p.runsDry(ready: 0.8, coming: [150, 150], elapsed: 0))  // nothing known yet
        p.made(chars: 150, took: 0.3, seconds: 3.5)
        XCTAssertFalse(p.runsDry(ready: 0.8, coming: [150, 150], elapsed: 0))
        p = VoicePace()
        p.made(chars: 150, took: 4, seconds: 3.5)
        XCTAssertTrue(p.runsDry(ready: 0.8, coming: [150, 150], elapsed: 0))
        XCTAssertFalse(p.runsDry(ready: 0.8, coming: [150], elapsed: 3.5))  // nearly there
        XCTAssertTrue(p.runsDry(ready: 5, coming: [150, 150, 300], elapsed: 0))  // a later one
    }

    func testTheFirstWordWaitsForTheEarbudsAndNoLonger() {
        // Just opened: the piece's own quiet start counts towards the wait.
        XCTAssertEqual(VoicePace.quietFirst(open: 0, lead: 0), 0.3, accuracy: 0.001)
        XCTAssertEqual(VoicePace.quietFirst(open: 0, lead: 0.1), 0.23, accuracy: 0.001)
        XCTAssertEqual(VoicePace.quietFirst(open: 0.1, lead: 0.1), 0.13, accuracy: 0.001)
        // Long open: a breath of a tenth at most, never less than nothing.
        XCTAssertEqual(VoicePace.quietFirst(open: 60, lead: 0.1), 0.03, accuracy: 0.001)
        XCTAssertEqual(VoicePace.quietFirst(open: 60, lead: 0), 0.1, accuracy: 0.001)
        XCTAssertEqual(VoicePace.quietFirst(open: 60, lead: 0.5), 0)
        // Played faster, the same wait takes more of it.
        XCTAssertEqual(VoicePace.quietFirst(open: 0, lead: 0.1, rate: 1.5), 0.38, accuracy: 0.001)
        // The soft start of a word is never early.
        for open in stride(from: 0.0, to: 1, by: 0.1) {
            XCTAssertGreaterThanOrEqual(open + VoicePace.quietFirst(open: open, lead: 0.1) + 0.1 - 0.03, VoicePace.earbudsWake - 0.001)
        }
    }

    func testTheShortFirstPieceTellsLittle() {
        var p = VoicePace(), now = Date()
        p.made(chars: 27, took: 0.4, seconds: 0.8, short: true, at: now)  // a normal day
        XCTAssertFalse(p.runsDry(ready: 1.2, coming: [120], elapsed: 0))
        now += 90
        p.made(chars: 27, took: 3, seconds: 0.8, short: true, at: now)
        XCTAssertTrue(p.runsDry(ready: 0.8, coming: [120], elapsed: 0))
    }
}

final class ReadingMapTests: XCTestCase {
    private func word(_ m: ReadingMap, _ s: Int, _ text: String, _ w: String, in page: String) -> String? {
        switch m.spot(sentence: s, range: (text as NSString).range(of: w)) {
        case .word(let r), .near(let r): (page as NSString).substring(with: r)
        case .missing: nil
        }
    }
    private func place(_ m: ReadingMap, _ s: Int, _ at: Int, _ n: Int = 1) -> Int? {
        switch m.spot(sentence: s, range: NSRange(location: at, length: n)) {
        case .word(let r), .near(let r): r.location
        case .missing: nil
        }
    }
    private func paragraph(_ n: Int) -> String { "Paragraph \(n) says the build passed and the app is installed, then names item\(n) as the next step for today." }

    /// Every word of paragraphs that share nearly all their words, in order.
    func testRepeatedPhrasesNeverPullItAway() {
        let page = (1...60).map(paragraph).joined(separator: "\n") as NSString
        let read = (20...40).map(paragraph)
        let m = ReadingMap(sentences: read, page: page as String)
        XCTAssertEqual(m.found, 1)
        var last = page.range(of: paragraph(20)).location - 1
        for (s, text) in read.enumerated() {
            let begins = page.range(of: text).location
            for r in ReadingMap.tokens(text).map(\.range) {
                XCTAssertEqual(m.spot(sentence: s, range: r), .word(NSRange(location: begins + r.location, length: r.length)))
                XCTAssertGreaterThan(begins + r.location, last)
                last = begins + r.location
            }
        }
    }

    func testWhichOfTwoTwinsIsBeingRead() {
        let text = "This very message was sent two times in the same chat."
        let page = text + "\n" + (1...30).map(paragraph).joined(separator: "\n") + "\n" + text
        let second = (page as NSString).range(of: text, options: .backwards).location
        XCTAssertEqual(place(ReadingMap(sentences: [text], page: page), 0, 0), second)
        XCTAssertEqual(place(ReadingMap(sentences: [text], page: page, start: 0), 0, 0), 0)
        XCTAssertEqual(place(ReadingMap(sentences: [text], page: page, start: second - 3), 0, 0), second)
    }

    func testWordsSaidDifferentlyStayInPlace() {
        let page = "We moved from v2.7 → 3.1x (see #42) and the reader is faster now. Nothing else changed in this build."
        let said = "We moved from version two point seven to three point one times, see number 42, and the reader is faster now."
        let m = ReadingMap(sentences: [said, "Nothing else changed in this build."], page: page)
        XCTAssertEqual(word(m, 0, said, "moved", in: page), "moved")
        XCTAssertEqual(word(m, 0, said, "reader", in: page), "reader")
        XCTAssertEqual(word(m, 1, "Nothing else changed in this build.", "build", in: page), "build")
        var last = 0
        for r in ReadingMap.tokens(said).map(\.range) {
            let at = place(m, 0, r.location, r.length)
            XCTAssertNotNil(at)
            XCTAssertGreaterThanOrEqual(at ?? 0, last)
            last = at ?? last
        }
    }

    /// A chat keeps only part of its messages on the page.
    func testAPartThatIsntOnThePage() {
        let read = (1...20).map { "Line \($0) tells of subject\($0) with topic\($0) and result\($0) at length\($0)." }
        let page = "Sidebar and other chats\n" + read[8...14].joined(separator: "\n") + "\nReply to Claude and the rest"
        let m = ReadingMap(sentences: read, page: page)
        for s in 8...14 { XCTAssertEqual(word(m, s, read[s], "topic\(s + 1)", in: page), "topic\(s + 1)") }
        for s in [0, 5, 18] { XCTAssertNil(word(m, s, read[s], "topic\(s + 1)", in: page)) }
    }

    /// Another chat about the same work shares phrases, but isn't the one being read.
    func testAnotherChatIsntTaken() {
        let read = (1...12).map { "In step \($0) the reader opens file\($0), checks the log for problem\($0), and then says that every test passed on run\($0)." }
        let page = (1...40).map { "Reply \($0) covers invoices\($0) and customers\($0). I looked and every test passed on Friday\($0), so billing\($0) can go out." }
            .joined(separator: "\n")
        let m = ReadingMap(sentences: read, page: page)
        XCTAssertEqual(m.found, 0)
        for (s, text) in read.enumerated() {
            for r in ReadingMap.tokens(text).map(\.range) { XCTAssertEqual(m.spot(sentence: s, range: r), .missing) }
        }
    }

    /// Its own words, in order, but in scraps between others.
    func testScrapsOfTheReadingArentIt() {
        let read = (1...12).map(paragraph)
        let words = read.joined(separator: " ").components(separatedBy: " ")
        let page = stride(from: 0, to: words.count - 4, by: 6).map { "Reply about something else, " + words[$0..<$0 + 4].joined(separator: " ") + ", which another chat could say too." }
            + (1...40).map { "Filler\($0) keeps\($0) going\($0)." }
        XCTAssertEqual(ReadingMap(sentences: read + (1...12).map { "Later part\($0) has words\($0) of its\($0) own\($0) kind\($0) here\($0)." }, page: page.joined(separator: "\n")).found, 0)
    }

    func testAStretchLeftOutOfTheReading() {
        let code = (1...80).map { "let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let page = "Here is what I changed in the reader today.\n" + code + "\nAfter that every test passed on the first run."
        let read = ["Here is what I changed in the reader today.", "After that every test passed on the first run."]
        let m = ReadingMap(sentences: read, page: page)
        XCTAssertEqual(m.found, 1)
    }

    func testVeryShortReadings() {
        let page = "Fixed it. More text here. Fixed it. The end"
        XCTAssertEqual(place(ReadingMap(sentences: ["Fixed it."], page: page), 0, 0), 26)
        XCTAssertEqual(place(ReadingMap(sentences: ["Fixed it."], page: page, start: 0), 0, 0), 0)
        XCTAssertNil(place(ReadingMap(sentences: ["Not there"], page: page), 0, 0))
        XCTAssertNil(place(ReadingMap(sentences: [""], page: ""), 0, 0))
    }

    func testTokensCountInUTF16AndIgnoreCase() {
        let t = ReadingMap.tokens("👍 Élan été हिन्दी")
        XCTAssertEqual(t.map(\.range), [NSRange(location: 3, length: 4), NSRange(location: 8, length: 3), NSRange(location: 12, length: 6)])
        XCTAssertEqual(ReadingMap.tokens("ÉLAN")[0].hash, t[0].hash)
    }

    func testALongPageIsQuick() {
        let page = (1...3000).map(paragraph).joined(separator: "\n")
        let read = (1500...1560).map(paragraph)
        let began = Date()
        let m = ReadingMap(sentences: read, page: page, start: (page as NSString).range(of: paragraph(1500)).location)
        XCTAssertGreaterThan(m.found, 0.99)
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)  // debug build, busy machines
        print("reading map of \(page.count) chars: \(Int(Date().timeIntervalSince(began) * 1000)) ms")
    }
}
