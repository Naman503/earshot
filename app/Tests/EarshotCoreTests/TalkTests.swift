import XCTest
@testable import EarshotCore

final class TalkTests: XCTestCase {
    // MARK: The gate

    private func run(_ gate: inout SpeechGate, _ level: Double, seconds: Double) -> Bool {
        var opened = false
        for _ in 0..<Int(seconds / SpeechGate.frame) { opened = gate.feed(level) || opened }
        return opened
    }

    func testSpeechOpensTheGateAndSilenceIsMeasured() {
        var g = SpeechGate()
        XCTAssertFalse(run(&g, -58, seconds: 2))
        XCTAssertTrue(run(&g, -30, seconds: 0.12))
        _ = run(&g, -30, seconds: 1)
        XCTAssertEqual(g.quiet, 0)
        _ = run(&g, -58, seconds: 0.5)
        XCTAssertEqual(g.quiet, 0.5, accuracy: 0.03)
    }

    func testAClickOrASteadyFanIsNotSpeech() {
        var g = SpeechGate()
        _ = run(&g, -60, seconds: 1)
        for _ in 0..<20 {  // typing: 40 ms of noise, four times a second
            XCTAssertFalse(run(&g, -25, seconds: 0.04))
            XCTAssertFalse(run(&g, -60, seconds: 0.2))
        }
        // A fan starting opens it once; it then becomes the room.
        _ = run(&g, -45, seconds: 20)
        g.close()
        XCTAssertFalse(run(&g, -45, seconds: 2))
        XCTAssertTrue(run(&g, -25, seconds: 0.2))
    }

    func testAMicrophoneStartingWithZerosDoesntMakeEverythingLoud() {
        var g = SpeechGate()
        XCTAssertFalse(run(&g, SpeechGate.level([Int16](repeating: 0, count: 320)), seconds: 1))
        XCTAssertFalse(run(&g, -58, seconds: 1))
        XCTAssertEqual(SpeechGate.level([Int16](repeating: 16384, count: 320)), -6, accuracy: 0.1)
    }

    // MARK: Sentences

    private func cut(_ text: String, by n: Int) -> [String] {
        var c = SentenceCutter(), out: [String] = [], rest = Substring(text)
        while !rest.isEmpty { out += c.add(String(rest.prefix(n))); rest = rest.dropFirst(n) }
        return out + c.finish()
    }

    func testSentencesComeOutTheSameHoweverTheyArrive() {
        let text = "It takes 3.5 seconds, e.g. on a Mac. Dr. Rao said “yes.” Then what?\nMore here! 1. Start"
        let want = ["It takes 3.5 seconds, e.g. on a Mac.", "Dr. Rao said “yes.”", "Then what?", "More here!", "1. Start"]
        for n in [1, 3, 7, 500] { XCTAssertEqual(cut(text, by: n), want, "by \(n)") }
    }

    func testOnlyALongFirstSentenceIsCutAtAComma() {
        let long = "SQLite is almost certainly the better choice, because it needs no server and one file is easy to copy. It is also fast, and well tested, and used everywhere you look."
        XCTAssertEqual(cut(long, by: 4), ["SQLite is almost certainly the better choice,", "because it needs no server and one file is easy to copy.",
                                         "It is also fast, and well tested, and used everywhere you look."])
        XCTAssertEqual(cut("Yes, I can hear you.", by: 2), ["Yes, I can hear you."])
    }

    // MARK: Turns

    func testWhatATurnMeans() {
        XCTAssertEqual(SpokenTurn(" ."), .nothing)
        XCTAssertEqual(SpokenTurn("Mm, uh..."), .nothing)
        XCTAssertEqual(SpokenTurn("Stop."), .hush)
        XCTAssertEqual(SpokenTurn("Um, okay, hang up."), .hangUp)
        XCTAssertEqual(SpokenTurn("Stop the server from restarting."), .say)
        XCTAssertEqual(SpokenTurn("Check the build and."), .unfinished)
        XCTAssertEqual(SpokenTurn("Yes."), .say)
    }

    func testAPlainTurn() {
        var f = TalkFlow()
        XCTAssertEqual(f.on(.sound), [])
        XCTAssertEqual(f.phase, .hearing)
        XCTAssertEqual(f.on(.partial("How far")), [])
        XCTAssertEqual(f.on(.final("How far is the moon?")), [.send("How far is the moon?")])
        XCTAssertEqual(f.phase, .thinking)
        XCTAssertEqual(f.on(.sentence("Far.")), [.speak("Far.")])
        XCTAssertEqual(f.phase, .speaking)
        _ = f.on(.replyEnded); _ = f.on(.played("Far.")); _ = f.on(.voiceEmpty)
        XCTAssertEqual(f.phase, .listening)
        // It was all heard: the next message carries no note.
        XCTAssertEqual(f.on(.final("Thanks.")), [.send("Thanks.")])
    }

    func testTalkingOverTheVoiceStopsItAndACoughDoesnt() {
        var f = TalkFlow()
        _ = f.on(.final("Tell me a story."))
        _ = f.on(.sentence("One.")); _ = f.on(.sentence("Two."))
        XCTAssertEqual(f.on(.sound), [.holdVoice])
        XCTAssertEqual(f.on(.partial("")), [])
        XCTAssertEqual(f.on(.final("")), [.resumeVoice])
        XCTAssertEqual(f.phase, .speaking)
        _ = f.on(.played("One."))
        XCTAssertEqual(f.on(.sound), [.holdVoice])
        XCTAssertEqual(f.on(.partial("No")), [.dropReply])
        XCTAssertEqual(f.on(.sentence("Three.")), [], "written after it was dropped")
        XCTAssertEqual(f.on(.final("No, a shorter one.")),
                       [.send("[You were interrupted. The last sentence they heard was: “One.”]\nNo, a shorter one.")])
    }

    func testStopOnlyStopsAndHangUpEnds() {
        var f = TalkFlow()
        _ = f.on(.final("Tell me a story.")); _ = f.on(.sentence("One."))
        _ = f.on(.sound)
        XCTAssertEqual(f.on(.partial("Stop")), [.dropReply])
        XCTAssertEqual(f.on(.final("Stop.")), [])
        XCTAssertEqual(f.phase, .listening)
        XCTAssertEqual(f.on(.final("What time is it?")), [.send("[You were interrupted before they heard any of that.]\nWhat time is it?")])
        XCTAssertEqual(f.on(.final("Hang up.")), [.dropReply, .hangUp])
    }

    func testAHalfSentenceWaitsForTheRest() {
        var f = TalkFlow()
        XCTAssertEqual(f.on(.final("Compare Postgres and")), [.waitForMore])
        _ = f.on(.sound)
        XCTAssertEqual(f.on(.waited), [], "already talking again")
        XCTAssertEqual(f.on(.final("SQLite.")), [.send("Compare Postgres and SQLite.")])
        _ = f.on(.replyEnded)
        XCTAssertEqual(f.on(.final("I think that")), [.waitForMore])
        _ = f.on(.sound)
        XCTAssertEqual(f.on(.final("")), [.waitForMore], "that was only a noise")
        XCTAssertEqual(f.on(.waited), [.send("I think that")])
    }

    func testSpeakingAgainWhileClaudeThinksReplacesTheReply() {
        var f = TalkFlow()
        _ = f.on(.final("What is a mutex?"))
        _ = f.on(.sound)
        XCTAssertEqual(f.on(.partial("In")), [.dropReply])
        XCTAssertEqual(f.on(.final("In Swift, I mean.")), [.send("In Swift, I mean.")])
    }

    func testTheVoiceDoesntStartOverSomeone() {
        var f = TalkFlow()
        _ = f.on(.final("What is a mutex?"))
        _ = f.on(.sound)
        XCTAssertEqual(f.on(.sentence("A lock.")), [.holdVoice, .speak("A lock.")])
        XCTAssertEqual(f.on(.sentence("Really.")), [.speak("Really.")])
        XCTAssertEqual(f.on(.final("")), [.resumeVoice])
    }

    // MARK: Claude's lines

    func testClaudesLines() {
        func e(_ s: String) -> TalkWire.Event { TalkWire.event(Data(s.utf8)) }
        XCTAssertEqual(e(#"{"type":"system","subtype":"init","model":"m","apiKeySource":"none"}"#), .started(model: "m", key: "none"))
        XCTAssertEqual(e(#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}}"#), .text("Hi"))
        XCTAssertEqual(e(#"{"type":"stream_event","event":{"delta":{"type":"thinking_delta","thinking":"x"}}}"#), .other)
        XCTAssertEqual(e(#"{"type":"result","is_error":false,"result":"Hi"}"#), .ended(error: nil))
        XCTAssertEqual(e(#"{"type":"result","is_error":true,"result":"Limit reached"}"#), .ended(error: "Limit reached"))
        XCTAssertEqual(e(#"{"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":true}}"#), .paidUsage)
        XCTAssertEqual(e(#"{"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":false}}"#), .other)
        XCTAssertEqual(e("not json"), .other)
        func hello(_ account: String) -> TalkWire.Event {
            e(#"{"type":"control_response","response":{"subtype":"success","request_id":"hello","response":{"account":"# + account + "}}}")
        }
        XCTAssertEqual(hello(#"{"subscriptionType":"Claude Team"}"#), .account(onPlan: true))
        XCTAssertEqual(hello(#"{"subscriptionType":"Claude Max","apiKeySource":"ANTHROPIC_API_KEY"}"#), .account(onPlan: false))
        XCTAssertEqual(hello("{}"), .account(onPlan: false))
        let line = TalkWire.user("a \"b\"\nc")
        XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1, "one line, whatever was said")
    }

    func testNoApiKeyReachesClaude() {
        let env = TalkWire.environment(["ANTHROPIC_API_KEY": "k", "ANTHROPIC_AUTH_TOKEN": "t", "CLAUDECODE": "1", "HOME": "/h"], claude: "/h/bin/claude")
        XCTAssertEqual(env, ["HOME": "/h", "PATH": "/h/bin:/usr/bin:/bin:/opt/homebrew/bin"])
        XCTAssertTrue(TalkWire.arguments().contains("--no-session-persistence"))
    }
}
