import XCTest
@testable import EarshotCore

final class LogFileTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("earshot-log-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    func testLinesAreDated() {
        let log = LogFile(url: dir.appendingPathComponent("a.log"))
        log.append("hello", at: Date(timeIntervalSince1970: 0))
        XCTAssertNotNil(read(log.url).range(of: #"^19(69|70)-\d\d-\d\d \d\d:\d\d:\d\d\.000 hello\n$"#, options: .regularExpression))
    }

    func testAFullLogIsPutAsideOnce() {
        let log = LogFile(url: dir.appendingPathComponent("a.log"), limit: 100)
        for i in 1...9 { log.append("line \(i)") }  // 31 bytes each: three to a file
        XCTAssertEqual(read(log.url).split(separator: "\n").map { $0.suffix(6) }, ["line 7", "line 8", "line 9"])
        XCTAssertEqual(read(log.oldURL).split(separator: "\n").map { $0.suffix(6) }, ["line 4", "line 5", "line 6"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
    }

    func testSurvivesDeletionAndASecondWriter() {
        let url = dir.appendingPathComponent("a.log")
        let one = LogFile(url: url), two = LogFile(url: url)
        one.append("one"); two.append("two"); one.append("three")
        XCTAssertEqual(read(url).split(separator: "\n").count, 3)
        try? FileManager.default.removeItem(at: dir)
        one.append("four")
        XCTAssertTrue(read(url).hasSuffix("four\n"))
    }
}

final class TableSpeechTests: XCTestCase {
    func testTwoColumns() {
        XCTAssertEqual(TableSpeech.lines([["Item", "Result"], ["Speed", "0.4 seconds"], ["Safe?", "Yes."]], header: true),
                       ["Item, Result", "Speed: 0.4 seconds.", "Safe?: Yes."])
    }

    func testMoreColumnsNameEachValueAndSkipGaps() {
        XCTAssertEqual(TableSpeech.lines([["Voice", "Memory", "Start:"], ["Kokoro", "840 MB", "7 s"], ["Pippa", "—", "1 s"], ["Off", "", ""]], header: true),
                       ["Voice, Memory, Start:", "Kokoro. Memory: 840 MB. Start: 7 s.", "Pippa. Start: 1 s.", "Off."])
    }

    func testWithoutNamesOrWithMergedCellsNothingIsGuessed() {
        XCTAssertEqual(TableSpeech.lines([["a", "b"], ["c", ""]], header: false), ["a, b", "c"])
        XCTAssertEqual(TableSpeech.lines([["A", "B", "C"], ["wide", "x"]], header: true), ["A, B, C", "wide, x"])
        XCTAssertEqual(TableSpeech.lines([], header: true), [])
    }

    func testMarkdown() {
        let md = "Before\n| Voice | **RAM** | Use |\n|:--|--:|---|\n| [Pippa](https://x.y) | 285 MB | a \\| b |\n| Kokoro | | `c` |\nAfter"
        XCTAssertEqual(SessionTranscript.speakable(md), "Before\nVoice, RAM, Use\nPippa. RAM: 285 MB. Use: a | b.\nKokoro. Use: c.\nAfter")
    }

    func testASpokenRowIsFoundInItsReply() {
        let reply = ReplySummary.Reply(id: "a", text: "Results\n\n| Voice | Memory | Start |\n|--|--|--|\n| Kokoro | 840 MB | 7 seconds |")
        XCTAssertEqual(ReplySummary.reply(containing: "Kokoro. Memory: 840 MB. Start: 7 seconds.", in: [reply])?.id, "a")
    }

    func testRowsAreReadAtTheNormalSpeed() {
        for line in ["Speed: 0.4 seconds.", "Kokoro. Memory: 840 MB. Start: 7 s."] { XCTAssertFalse(TextPrep.isTechnical(line), line) }
    }
}

final class SpeedRampTests: XCTestCase {
    func testClimbsToTheTopAndStays() {
        let ramp = SpeedRamp(lengths: Array(repeating: 120, count: 40), from: 0, low: 2.7, high: 3.1)
        let speeds = (0..<40).map(ramp.speed)
        XCTAssertEqual(speeds[0], 2.7, accuracy: 0.001)
        XCTAssertEqual(speeds, speeds.sorted())
        XCTAssertLessThan(zip(speeds, speeds.dropFirst()).map { $1 - $0 }.max()!, 0.02)  // no step you'd notice
        XCTAssertEqual(speeds[10], 2.84, accuracy: 0.02)  // half a minute in
        XCTAssertEqual(speeds[39], 3.1, accuracy: 0.001)
        XCTAssertEqual(ramp.speed(at: 99), 3.1, accuracy: 0.001)
    }

    func testOnlyLongReadingsClimb() {
        let long = Array(repeating: 120, count: 40)
        XCTAssertTrue(SpeedRamp.isLong(long, from: 0, at: 2.7))
        XCTAssertFalse(SpeedRamp.isLong([100, 100], from: 0, at: 2.7))
        XCTAssertFalse(SpeedRamp.isLong(long, from: 36, at: 2.7))  // carrying on near the end
        XCTAssertFalse(SpeedRamp.isLong([], from: 0, at: 2.7))
    }

    func testStartsWhereTheReadingStarts() {
        let ramp = SpeedRamp(lengths: Array(repeating: 200, count: 40), from: 10, low: 2, high: 2.5)
        XCTAssertEqual(ramp.speed(at: 10), 2, accuracy: 0.001)
        XCTAssertEqual(ramp.speed(at: 39), 2.5, accuracy: 0.001)
        XCTAssertEqual(SpeedRamp(lengths: [5, 5], from: 7, low: 2, high: 3).speed(at: 1), 2)  // out of range: no crash
        XCTAssertEqual(SpeedRamp(lengths: [], from: 0, low: 2, high: 3).speed(at: 0), 1)
    }

    func testNeverSlowsDown() {
        let ramp = SpeedRamp(lengths: Array(repeating: 200, count: 40), from: 0, low: 3.3, high: 3.1)
        XCTAssertEqual(Set((0..<40).map(ramp.speed)), [3.3])
    }

    private func assertNudge(_ n: SpeedRamp.Nudge, _ normal: Double, _ top: Double, _ heard: Double, line: UInt = #line) {
        XCTAssertEqual(n.normal, normal, accuracy: 0.001, line: line)
        XCTAssertEqual(n.top, top, accuracy: 0.001, line: line)
        XCTAssertEqual(n.heard, heard, accuracy: 0.001, line: line)
    }

    func testSpeedKeysOnTheWayUpMoveTheNormalSpeed() {
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 3.1, heard: 2.85, by: 0.1), 2.8, 3.1, 2.95)
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 3.1, heard: 2.85, by: -0.1), 2.6, 3.1, 2.75)
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 3.1, heard: 3.05, by: 0.1), 2.8, 3.1, 3.1)
        assertNudge(SpeedRamp.nudge(normal: 3.05, top: 3.1, heard: 3.05, by: 0.1), 3.15, 3.1, 3.15)  // past the top
    }

    func testSpeedKeysAtTheTopMoveTheTop() {
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 3.1, heard: 3.1, by: 0.1), 2.7, 3.2, 3.2)
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 3.1, heard: 3.1, by: -0.1), 2.7, 3.0, 3.0)
        assertNudge(SpeedRamp.nudge(normal: 3.0, top: 3.05, heard: 3.05, by: -0.1), 2.95, 2.95, 2.95)  // under the normal speed
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 2.7, heard: 2.7, by: -0.1), 2.6, 2.6, 2.6)  // stays down
        assertNudge(SpeedRamp.nudge(normal: 2.7, top: 4.0, heard: 4.0, by: 0.1), 2.7, 4.0, 4.0)
    }

    func testSpeedKeysWithTheNormalSpeedOverTheTopMoveTheNormalSpeed() {
        assertNudge(SpeedRamp.nudge(normal: 3.3, top: 3.1, heard: 3.3, by: -0.1), 3.2, 3.1, 3.2)
        assertNudge(SpeedRamp.nudge(normal: 3.3, top: 3.1, heard: 3.3, by: 0.1), 3.4, 3.1, 3.4)
        assertNudge(SpeedRamp.nudge(normal: 3.15, top: 3.1, heard: 3.15, by: -0.1), 3.05, 3.05, 3.05)
    }

    func testAClimbFollowsItsSettings() {
        let lengths = [Int](repeating: 100, count: 160)
        let was = SpeedRamp.Ends(normal: 2.7, top: 3.1)
        let ramp = SpeedRamp(lengths: lengths, from: 0, low: 2.7, high: 3.1)
        XCTAssertEqual(ramp.remade(lengths: lengths, at: 8, was: was, now: was), ramp)
        let slower = ramp.remade(lengths: lengths, at: 8, was: was, now: .init(normal: 2.0, top: 3.1))
        XCTAssertEqual(slower.speed(at: 8), 2.0, accuracy: 0.001)
        XCTAssertEqual(slower.speed(at: 159), 3.1, accuracy: 0.001)
        let higher = ramp.remade(lengths: lengths, at: 8, was: was, now: .init(normal: 2.7, top: 3.5))
        XCTAssertEqual(higher.speed(at: 8), ramp.speed(at: 8), accuracy: 0.001)
        XCTAssertEqual(higher.speed(at: 159), 3.5, accuracy: 0.001)
        let lower = ramp.remade(lengths: lengths, at: 159, was: was, now: .init(normal: 2.7, top: 2.9))
        XCTAssertEqual(lower.speed(at: 159), 2.9, accuracy: 0.001)
    }
}

final class PaceTests: XCTestCase {
    private func paces(_ targets: [Double], _ lengths: [Int], from start: Int = 0) -> [Pace] {
        targets.indices.map { Pace.of($0, startingAt: start, targets: targets, lengths: lengths) }
    }

    func testEachSentenceGoesOnFromTheOneBefore() {
        let p = paces([2.7, 2.7, 3.75, 3.75, 2.7, 2.7], [100, 100, 200, 100, 200, 100])
        for (a, b) in zip(p, p.dropFirst()) { XCTAssertEqual(a.to, b.from) }
        XCTAssertEqual(p[1], Pace(2.7))
        XCTAssertEqual(p[2], Pace(from: 2.7, to: 3.75))
        XCTAssertEqual(p[4], Pace(from: 3.75, to: 2.7))
    }

    func testAShortLineEndsPartWay() {
        let p = paces([2.7, 3.75, 2.7], [100, 40, 100])
        XCTAssertEqual(p[1].to, 2.7 + 0.5 * 40 / (15 * 3.75), accuracy: 0.001)
        XCTAssertEqual(p[2], Pace(from: p[1].to, to: 2.7))
    }

    func testNothingToGlideFromAtTheStart() {
        XCTAssertEqual(paces([2.7, 3.75, 2.7], [100, 100, 100], from: 1)[1], Pace(3.75))
        XCTAssertEqual(Pace.of(9, startingAt: 0, targets: [2], lengths: [5]), Pace(2))  // out of range: no crash
        XCTAssertEqual(Pace.of(0, startingAt: 0, targets: [], lengths: []), Pace(1))
    }
}

final class LogTextTests: XCTestCase {
    func testErrorsKeepWhereAndWhatKindButNotTheText() {
        let raw = """
        Traceback (most recent call last):
          File "/x/server.py", line 440, in main
            speak(text)
        ValueError: cannot say my secret words
        KeyError
        WARNING: Unexpected len(ps) == 600 > 510 and ps == 'maɪ sˈiːkɹət'
        """
        XCTAssertEqual(LogText.withoutContent(raw), """
        Traceback (most recent call last):
        File "/x/server.py", line 440, in main
        [11 chars]
        ValueError: [26 chars]
        KeyError
        [65 chars]
        """)
    }
}

final class WordFinderTests: XCTestCase {
    /// 60 paragraphs that share most of their words.
    private let page = (1...60).map { "Paragraph \($0) says the build passed and the app is installed, then names item\($0) as the next step for today." }.joined(separator: "\n")

    /// Speaks `text` word by word; returns how many words were placed.
    private func speak(_ text: String, _ finder: inout WordFinder) -> Int {
        let words = text.split(separator: " ").map(String.init)
        return words.indices.filter { finder.locate(words[$0], next: words[($0 + 1)...].prefix(4).joined(separator: " ")) != nil }.count
    }
    private func paragraph(_ n: Int) -> String { page.components(separatedBy: "\n")[n - 1] }
    private func end(of n: Int) -> Int { NSMaxRange((page as NSString).range(of: "item\(n) as")) }

    func testFollowsWithoutRunningAhead() {
        var f = WordFinder(text: page)
        for n in 1...5 { XCTAssertEqual(speak(paragraph(n), &f), 20) }
        XCTAssertLessThan(f.cursor, end(of: 6))
        XCTAssertGreaterThan(f.cursor, end(of: 5))
    }

    /// A skip far beyond the lines nearby used to lose the highlight for good.
    func testFindsItsPlaceAfterSkippingFarAheadAndBack() {
        var f = WordFinder(text: page)
        _ = speak(paragraph(2), &f)
        for n in [50, 5] {
            f.expectJump()
            XCTAssertGreaterThanOrEqual(speak(paragraph(n) + " " + paragraph(n + 1), &f), 30, "paragraph \(n)")
            XCTAssertGreaterThan(f.cursor, end(of: n + 1))
            XCTAssertLessThan(f.cursor, end(of: n + 2))
        }
    }

    /// Nobody said the voice would skip (a long stretch was left out).
    func testFindsItsPlaceByItselfOnceClearlyLost() {
        let other = "Entirely separate closing words follow here, quite unlike anything above them."
        var f = WordFinder(text: page + "\n" + other)
        _ = speak(paragraph(2), &f)
        XCTAssertGreaterThanOrEqual(speak(other, &f), 8)
    }

    func testWordsNotOnThePageDontPullItAway() {
        var f = WordFinder(text: page)
        _ = speak(paragraph(3), &f)
        let at = f.cursor
        XCTAssertEqual(speak("completely different wording spoken here instead", &f), 0)
        XCTAssertEqual(f.cursor, at)
        XCTAssertEqual(speak(paragraph(4), &f), 20)
    }

    func testCarriesOnAfterAReload() {
        var f = WordFinder(text: page)
        XCTAssertTrue(f.resume(after: "names item30"))
        XCTAssertEqual(f.locate("as", next: "the next step").map(\.location), end(of: 30) - 2)
        XCTAssertFalse(f.resume(after: "not on the page"))
        XCTAssertNil(f.locate("—", next: ""))
    }

    /// The page was rebuilt and nothing says where reading was: starting from
    /// the top used to settle on an earlier repeat of the same words.
    func testLostWaitsForAPhraseThatStandsOnce() {
        var f = WordFinder(text: page, cursor: nil)
        XCTAssertNil(f.locate("says", next: "the build passed and the app"))
        XCTAssertTrue(f.lost)
        XCTAssertGreaterThanOrEqual(speak(paragraph(40), &f), 18)
        XCTAssertFalse(f.lost)
        XCTAssertGreaterThan(f.cursor, end(of: 40))
        XCTAssertLessThan(f.cursor, end(of: 41))
    }

    /// The same message twice in a chat: never sure, so the later one.
    func testLostSettlesForTheLastOfTwins() {
        let twin = "This very message was sent two times in the same chat, word for word, by the same person on one day."
        let text = twin + "\n" + page + "\n" + twin
        var f = WordFinder(text: text, cursor: nil)
        XCTAssertGreaterThanOrEqual(speak(twin, &f), 8)
        XCTAssertEqual(f.cursor, (text as NSString).length - 1)
    }

    func testAnAnchorThatStandsTwice() {
        let text = "one two three four five\n" + page + "\none two three four five six"
        var known = WordFinder(text: text, cursor: 0)
        XCTAssertTrue(known.resume(after: "three four five"))
        XCTAssertLessThan(known.cursor, 30)
        var lost = WordFinder(text: text, cursor: nil)
        XCTAssertTrue(lost.resume(after: "three four five"))
        XCTAssertGreaterThan(lost.cursor, 1000)
        XCTAssertFalse(lost.lost)
    }
}

final class ReplyAskTests: XCTestCase {
    func testHeadingWinsAndKeepsItsLines() {
        let md = "Fixed. Is it fast? Yes.\n\n## What I need from you\n- Approve the **M1 plan**.\n- Sign in to Vercel.\n\n## Notes\nNothing else."
        XCTAssertEqual(ReplyAsk.find(in: md)?.question, "Approve the M1 plan.\nSign in to Vercel.")
        XCTAssertEqual(ReplyAsk.find(in: "All done.\nQuestions for you\nKeep the old log?")?.question, "Keep the old log?")
    }

    func testLastQuestionThenRequests() {
        XCTAssertEqual(ReplyAsk.find(in: "Why was it slow? The cache.\n\nI fixed it.\n\nShould I push it?")?.question, "Should I push it?")
        XCTAssertEqual(ReplyAsk.find(in: "Built it. You need to plug in the phone. Then it installs.")?.question, "You need to plug in the phone.")
    }

    func testAnsweredQuestionsArentAsks() {
        XCTAssertNil(ReplyAsk.find(in: "Why was it slow? The cache.\nI fixed it."))
        XCTAssertEqual(ReplyAsk.find(in: "Is it fast? Yes.\nYou need to plug in the phone.")?.question, "You need to plug in the phone.")
        XCTAssertEqual(ReplyAsk.find(in: "Done.\nShould I push it? It takes a minute.")?.question, "Should I push it?")
        XCTAssertEqual(ReplyAsk.find(in: "You need to sign in first.\nWhich one do you prefer?")?.question, "You need to sign in first.\nWhich one do you prefer?")
    }

    func testSectionEndsAtABoldHeading() {
        XCTAssertEqual(ReplyAsk.find(in: "**What I need from you**\n- Approve the plan.\n\n**Notes**\nNothing else.")?.question, "Approve the plan.")
    }

    func testNothingNeeded() {
        for t in ["Fixed the bug and pushed it. All 73 tests pass.", "", "## Decisions made\nKept the old name."] { XCTAssertNil(ReplyAsk.find(in: t), t) }
    }

    func testSpokenOptions() {
        XCTAssertEqual(ReplyAsk(question: "Which first?", options: ["Tables", "Log", "Speed"]).spoken, "Which first?\nYour options: Tables, Log, or Speed.")
        XCTAssertEqual(ReplyAsk(question: "Push it?").spoken, "Push it?")
    }

    private func line(_ id: String, _ content: String) -> String {
        #"{"type":"assistant","message":{"id":"\#(id)","content":[\#(content)]}}"#
    }

    func testABoxThatNoLongerAsksClearsTheEarlierOne() {
        let box = { (input: String) in #"{"type":"tool_use","name":"mcp__ccd_turn__wrap_up","input":{\#(input)}}"# }
        let tail = [line("a", box(#""recap":"r","ask":"Push it?""#)), line("b", box(#""recap":"r""#)), line("c", #"{"type":"text","text":"Pushed."}"#)].joined(separator: "\n")
        XCTAssertEqual(ReplySummary.replies(inTail: tail).map(\.ask), [nil])
    }

    func testAskedInTheBoxOrACard() {
        let box = #"{"type":"tool_use","name":"mcp__ccd_turn__wrap_up","input":{"recap":"r","ask":"Which first?","actions":"[{\"label\":\"Tables\"},{\"action\":\"commit\"}]"}}"#
        let card = #"{"type":"tool_use","name":"AskUserQuestion","input":{"questions":[{"question":"Which app?","options":[{"label":"Hub"},{"label":"Admin"}]}]}}"#
        let text = { (t: String) in #"{"type":"text","text":"\#(t)"}"# }
        let tail = [line("a", text("Working on it.")), line("b", box), line("c", text("Here is the reply.")), line("d", text("Next turn.")), line("e", card)].joined(separator: "\n")
        let replies = ReplySummary.replies(inTail: tail)
        XCTAssertEqual(replies.map(\.id), ["a", "c", "d"])
        XCTAssertEqual(replies.map(\.ask), [nil, ReplyAsk(question: "Which first?", options: ["Tables"]), ReplyAsk(question: "Which app?", options: ["Hub", "Admin"])])
    }
}
