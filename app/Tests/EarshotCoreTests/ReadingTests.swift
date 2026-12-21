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
        let ramp = SpeedRamp(lengths: Array(repeating: 120, count: 40), from: 0, low: 2.5, high: 3.1)!
        let speeds = (0..<40).map(ramp.speed)
        XCTAssertEqual(speeds[0], 2.5, accuracy: 0.001)
        XCTAssertEqual(speeds.last!, 3.1, accuracy: 0.001)
        XCTAssertEqual(speeds, speeds.sorted())
        XCTAssertLessThan(zip(speeds.dropFirst(), speeds).map(-).max()!, 0.06)  // no step you'd notice
        XCTAssertEqual(ramp.speed(at: 99), 3.1, accuracy: 0.001)
    }

    func testShortReadingsAreLeftAlone() {
        XCTAssertNil(SpeedRamp(lengths: [100, 100], from: 0, low: 2.5, high: 3.1))
        // Carrying on near the end: what's left is short.
        XCTAssertNil(SpeedRamp(lengths: Array(repeating: 120, count: 40), from: 36, low: 2.5, high: 3.1))
        XCTAssertNil(SpeedRamp(lengths: [], from: 0, low: 2.5, high: 3.1))
    }

    func testStartsWhereTheReadingCarriesOn() {
        let ramp = SpeedRamp(lengths: Array(repeating: 200, count: 40), from: 10, low: 2, high: 3)!
        XCTAssertEqual(ramp.speed(at: 10), 2, accuracy: 0.001)
        XCTAssertEqual(ramp.speed(at: 39), 3, accuracy: 0.001)
    }

    func testNeverSlowsDownAndShiftsAsOne() {
        var ramp = SpeedRamp(lengths: Array(repeating: 200, count: 40), from: 0, low: 3, high: 2.5)!
        XCTAssertEqual(Set((0..<40).map(ramp.speed)), [2.5])
        ramp.shift(by: 0.1)
        XCTAssertEqual(ramp.speed(at: 5), 2.6, accuracy: 0.001)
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
