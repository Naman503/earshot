import XCTest
@testable import EarshotCore

final class TextPrepTests: XCTestCase {
    func testCleanRemovesURLsCitationsAndEmoji() {
        let s = TextPrep.clean("Read this[12] at https://x.com/a now 🚀.\n\n  Next   para ")
        XCTAssertEqual(s, "Read this at now.\nNext para")
    }

    func testChunksSplitSentencesAndKeepFirstShort() {
        let long = "This opening sentence is deliberately long, with several clauses, so that the first chunk has to be split early for a fast start. Short one."
        let chunks = TextPrep.chunks(long)
        XCTAssertGreaterThan(chunks.count, 2)
        XCTAssertLessThanOrEqual(chunks[0].count, 110)
        XCTAssertEqual(chunks.last, "Short one.")
    }

    func testMainContentSkipsMenus() {
        let para = String(repeating: "Real article text goes here. ", count: 5)
        let page = "Home\nNews\nSign in\nThe Big Headline Today\nBy A. Writer, 2 Nov\n\(para)\nMore"
        XCTAssertEqual(TextPrep.mainContent(page), "The Big Headline Today\nBy A. Writer, 2 Nov\n\(para)\nMore")
        XCTAssertEqual(TextPrep.mainContent("short\nlines"), "short\nlines")
    }

    func testObjectReplacementBreaksLinesAndPreambleIsDropped() {
        XCTAssertEqual(TextPrep.clean("Home\u{FFFC}News\u{FFFC}\u{FFFC}Story"), "Home\nNews\nStory")
        XCTAssertEqual(TextPrep.dropPreamble("Here is a summary of the page:\n\nThe PR was merged."), "The PR was merged.")
        XCTAssertEqual(TextPrep.dropPreamble("Here’s a brief summary: Rain tomorrow."), "Rain tomorrow.")
        XCTAssertEqual(TextPrep.dropPreamble("The vote passed."), "The vote passed.")
    }

    func testChatLabelsAreDropped() {
        XCTAssertEqual(TextPrep.clean("Claude responded: Good news.\nYou said: hi"), "Good news.\nhi")
    }

    func testSectionsRespectSize() {
        let text = (1...10).map { "Paragraph \($0) " + String(repeating: "x", count: 40) }.joined(separator: "\n")
        let parts = TextPrep.sections(text, size: 120)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 120 })
        XCTAssertEqual(parts.joined(separator: "\n"), text)
    }

    func testSectionUnitRunsHeadingToHeading() {
        let text = "Intro\nSome intro text here.\nSetup\nInstall it first.\nThen run it.\nUsage\nUse it daily."
        XCTAssertEqual(TextUnits.substring(.section, in: text, at: text.distance(from: text.startIndex, to: text.range(of: "Then")!.lowerBound)),
                       "Setup\nInstall it first.\nThen run it.")
    }

    func testExpandParagraphs() {
        let p = { (n: Int) in "Paragraph \(n) has enough words in it to count as real." }
        let before = [p(1), "Heading", p(2), p(3)].joined(separator: "\n")
        let after = [p(5), "Copy", p(6), "Next heading", p(7)].joined(separator: "\n")
        XCTAssertEqual(TextUnits.expand(current: p(4), before: before, after: after, paragraphsBefore: 0, paragraphsAfter: 0), p(4))
        XCTAssertEqual(TextUnits.expand(current: p(4), before: before, after: after, paragraphsBefore: 2, paragraphsAfter: 2),
                       [p(2), p(3), p(4), p(5), "Copy", p(6)].joined(separator: "\n"))
        XCTAssertEqual(TextUnits.expand(current: p(4), before: before, after: after, paragraphsBefore: 3, paragraphsAfter: -1),
                       [p(1), "Heading", p(2), p(3), p(4), p(5), "Copy", p(6), "Next heading", p(7)].joined(separator: "\n"))
    }

    func testPronunciationsAndParagraphChunks() {
        let fixes = [Pronunciation(word: "Eazeebox", say: "easy box"), Pronunciation(word: "SQL", say: "sequel")]
        XCTAssertEqual(TextPrep.apply(fixes, to: "Eazeebox uses SQL; eazeebox's SQLite"), "easy box uses sequel; easy box's SQLite")
        let chunks = TextPrep.chunksWithParagraphs("One. Two.\nThree.")
        XCTAssertEqual(chunks.map(\.paragraph), [0, 0, 1])
    }

    func testSentenceAndParagraphUnits() {
        let text = "First one. Second one here.\nOther paragraph."
        XCTAssertEqual(TextUnits.substring(.sentence, in: text, at: 14), "Second one here.")
        XCTAssertEqual(TextUnits.fromSentence(in: "First one. Second one here. Third.", at: 14), "Second one here. Third.")
        XCTAssertEqual(TextUnits.fromSentence(in: "First one.", at: 3), "First one.")
        XCTAssertEqual(TextUnits.fromSentence(in: "2. Open the page. Then save.", at: 8), "2. Open the page. Then save.")
        // Emoji take two UTF-16 units: the offset must still land in the right sentence.
        let emoji = "💬💬💬💬💬💬 Done. Next step now."
        XCTAssertEqual(TextUnits.fromSentence(in: emoji, at: (emoji as NSString).range(of: "Next").location), "Next step now.")
        XCTAssertEqual(TextUnits.substring(.paragraph, in: text, at: 2), "First one. Second one here.")
        XCTAssertEqual(TextUnits.substring(.fromHere, in: text, at: 14), "Second one here.\nOther paragraph.")
    }
}

final class TapRecognizerTests: XCTestCase {
    private func touch(_ n: Int, at t: Double, dx: CGFloat = 0) -> TapRecognizer.Frame {
        .init(time: t, points: (0..<n).map { CGPoint(x: 0.2 + CGFloat($0) * 0.1 + dx, y: 0.5) })
    }

    func testFourFingerTap() {
        var r = TapRecognizer()
        var out: [TrackpadTap] = []
        out += r.feed(touch(2, at: 0.00))
        out += r.feed(touch(4, at: 0.03))
        out += r.feed(touch(4, at: 0.10))
        out += r.feed(touch(0, at: 0.15))
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 1)])
    }

    func testFirstTapIsReportedWhileWaitingForMore() {
        var r = TapRecognizer()
        r.maxTaps = [3: 3]
        _ = r.feed(touch(3, at: 0)); _ = r.feed(touch(0, at: 0.08))
        XCTAssertEqual(r.waitingFirstTap, 3)  // waiting: could still become a double tap
        _ = r.feed(touch(3, at: 0.2)); _ = r.feed(touch(0, at: 0.28))
        XCTAssertNil(r.waitingFirstTap)       // a second tap: no longer a first tap
        XCTAssertEqual(r.tick(now: 1), [TrackpadTap(fingers: 3, taps: 2)])
    }

    func testShortFirstPieceCutsAtANaturalPause() {
        XCTAssertEqual(TextPrep.firstPiece(of: "This sentence is here so the reader has plenty of speech.", limit: 32),
                       "This sentence is here")
        XCTAssertEqual(TextPrep.firstPiece(of: "Done, and all sixty seven tests are green now.", limit: 32), "Done, and all sixty seven tests")
        XCTAssertEqual(TextPrep.firstPiece(of: "Yes, it works on the first tap now.", limit: 32), "Yes, it works on the first tap")
        let pieces = TextPrep.pieces("This sentence is here so the reader has plenty of speech to work with. Next one.", technical: .fast, firstMax: 32).map(\.text)
        XCTAssertEqual(pieces, ["This sentence is here", "so the reader has plenty of speech to work with.", "Next one."])
    }

    func testInstantSingleTapFiresAtOnceAndOnlyOnce() {
        var r = TapRecognizer()
        r.maxTaps = [3: 3, 4: 2]
        r.instant = [3]
        _ = r.feed(touch(3, at: 0))
        XCTAssertEqual(r.feed(touch(0, at: 0.08)), [TrackpadTap(fingers: 3, taps: 1)])  // no 0.3 s wait
        XCTAssertEqual(r.tick(now: 1), [])  // not reported a second time
        // A double tap is still reported as one (stops what the first tap started).
        _ = r.feed(touch(3, at: 2)); let first = r.feed(touch(0, at: 2.08))
        _ = r.feed(touch(3, at: 2.2)); _ = r.feed(touch(0, at: 2.28))
        XCTAssertEqual(first + r.tick(now: 3), [TrackpadTap(fingers: 3, taps: 1), TrackpadTap(fingers: 3, taps: 2)])
        // Other finger counts still wait.
        _ = r.feed(touch(4, at: 5))
        XCTAssertEqual(r.feed(touch(0, at: 5.08)), [])
    }

    func testTripleTap() {
        var r = TapRecognizer()
        r.maxTaps = [4: 3]
        var out: [TrackpadTap] = []
        for i in 0..<3 {
            let t = Double(i) * 0.2
            out += r.feed(touch(4, at: t)) + r.feed(touch(0, at: t + 0.08))
        }
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 3)])
        out = r.feed(touch(4, at: 2)) + r.feed(touch(0, at: 2.08)) + r.feed(touch(4, at: 2.2)) + r.feed(touch(0, at: 2.28))
        out += r.tick(now: 2.7)
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 2)])
    }

    func testSwipeIsNotATap() {
        var r = TapRecognizer()
        var out = r.feed(touch(4, at: 0))
        out += r.feed(touch(4, at: 0.1, dx: 0.2))
        out += r.feed(touch(0, at: 0.2))
        XCTAssertTrue(out.isEmpty)
    }

    func testDoubleTapWaitsForSecondTap() {
        var r = TapRecognizer()
        r.maxTaps = [4: 2]
        var out = r.feed(touch(4, at: 0)) + r.feed(touch(0, at: 0.1))
        XCTAssertTrue(out.isEmpty)
        out += r.feed(touch(4, at: 0.25)) + r.feed(touch(0, at: 0.32))
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 2)])

        out = r.feed(touch(4, at: 1.0)) + r.feed(touch(0, at: 1.1))
        out += r.tick(now: 1.5)
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 1)])
    }
}

final class OCRLayoutTests: XCTestCase {
    func testGroupsLinesIntoParagraphs() {
        let lines = [
            OCRLayout.Line(text: "Title", rect: CGRect(x: 10, y: 10, width: 200, height: 30)),
            OCRLayout.Line(text: "first line of a para-", rect: CGRect(x: 10, y: 60, width: 300, height: 16)),
            OCRLayout.Line(text: "graph continues", rect: CGRect(x: 10, y: 80, width: 280, height: 16)),
            OCRLayout.Line(text: "Second paragraph", rect: CGRect(x: 10, y: 130, width: 300, height: 16)),
        ]
        let blocks = OCRLayout.blocks(lines)
        XCTAssertEqual(blocks.map(\.text), ["Title", "first line of a paragraph continues", "Second paragraph"])
        XCTAssertEqual(OCRLayout.blockIndex(at: CGPoint(x: 50, y: 85), in: blocks), 1)
    }

    func testColumnSkipsSidebar() {
        // A sidebar (x 20–200) beside the chat (x 300–900), interleaved by height.
        let lines = [
            OCRLayout.Line(text: "codex", rect: CGRect(x: 20, y: 100, width: 80, height: 14)),
            OCRLayout.Line(text: "First paragraph of the reply.", rect: CGRect(x: 300, y: 110, width: 600, height: 14)),
            OCRLayout.Line(text: "eb-elsa", rect: CGRect(x: 20, y: 160, width: 90, height: 14)),
            OCRLayout.Line(text: "Short line.", rect: CGRect(x: 300, y: 170, width: 120, height: 14)),
            OCRLayout.Line(text: "Indented bullet text", rect: CGRect(x: 322, y: 230, width: 400, height: 14)),
        ]
        let blocks = OCRLayout.blocks(lines)
        let tapped = blocks.firstIndex { $0.text == "Short line." }!
        let column = OCRLayout.column(of: tapped, in: blocks).map { blocks[$0].text }
        XCTAssertEqual(column, ["First paragraph of the reply.", "Short line.", "Indented bullet text"])
    }

    func testSpeedSplit() {
        XCTAssertEqual(speedSplit(1.0).model, 1.0)
        let s = speedSplit(2.0)
        XCTAssertEqual(s.model * s.stretch, 2.0, accuracy: 0.0001)
        XCTAssertEqual(s.model, 1.35)
    }
}

final class NotificationTests: XCTestCase {
    func testAppNameFromDescription() {
        XCTAssertEqual(BannerNote.appName(description: "Script Editor, Earshot test, From Rahul, Body", title: "Earshot test"), "Script Editor")
        XCTAssertEqual(BannerNote.appName(description: "WhatsApp, Rahul, hi", title: ""), "WhatsApp")
    }

    func testQuietHoursWrapMidnight() {
        XCTAssertTrue(inQuietHours(23, start: 22, end: 8))
        XCTAssertTrue(inQuietHours(3, start: 22, end: 8))
        XCTAssertFalse(inQuietHours(12, start: 22, end: 8))
        XCTAssertTrue(inQuietHours(13, start: 13, end: 14))
        XCTAssertFalse(inQuietHours(5, start: 0, end: 0))
    }
}

final class AutoReadTests: XCTestCase {
    func testInsertionIsFoundAsWholeLines() {
        let old = "Chat\nYou: hi\nInput box"
        let new = "Chat\nYou: hi\nBot: Hello there, how can I help?\nInput box"
        XCTAssertEqual(TextDiff.change(from: old, to: new), .inserted("Bot: Hello there, how can I help?"))
    }

    func testNewPageAndNoChange() {
        XCTAssertEqual(TextDiff.change(from: "a b c", to: "a b c"), .none)
        XCTAssertEqual(TextDiff.change(from: String(repeating: "old page ", count: 20), to: String(repeating: "new site ", count: 20)), .replaced)
        XCTAssertEqual(TextDiff.change(from: "keep this text and that", to: "keep this text"), .none)
    }

    func testSpeakableDropsTypedTextAndChrome() {
        let inserted = "what is a tap\nA tap is a quick touch.\nCopy\n2:31 PM"
        XCTAssertEqual(TextDiff.speakable(inserted, typed: "what is a tap"), "A tap is a quick touch.")
        XCTAssertNil(TextDiff.speakable("Copy\nShare", typed: nil))
    }

    func testRulesPickMostSpecific() {
        let rules = AutoReadRule.defaults.map { r -> AutoReadRule in var r = r; r.enabled = true; return r }
        XCTAssertEqual(AutoReadRule.match(rules, host: "gemini.google.com", app: "Brave")?.pattern, "gemini.google.com")
        XCTAssertEqual(AutoReadRule.match(rules, host: "www.google.com", app: "Brave")?.pattern, "google.com")
        XCTAssertNil(AutoReadRule.match(rules, host: "notgoogle.com", app: "Brave"))
        XCTAssertTrue(AutoReadRule(pattern: "app:WhatsApp", enabled: true, newContent: true, newPage: .nothing).matches(host: nil, app: "whatsapp"))
    }
}

final class TechnicalTextTests: XCTestCase {
    func testCommandsCodeAndToolRowsAreTechnical() {
        for line in [
            "grep -n \"dictation\" ~/Library/Logs/Earshot/earshot.log | tail -25",
            "$ npm install",
            "git commit -m \"Fix highlight\"",
            "Ran 3 commands",
            "Read TextGrabber.swift",
            "Edited Sources/Earshot/Reader.swift",
            "let words = SpokenWord.grouped(result.words)",
            "{\"type\": \"audio\", \"id\": 7}",
            "/Users/naman/Device/earshot/app/Sources/Earshot/HUD.swift",
            "if (x == 1 && y != 2) {",
        ] {
            XCTAssertTrue(TextPrep.isTechnical(line), line)
        }
    }

    func testProseIsNotTechnical() {
        for line in [
            "Read it again when you have a moment.",
            "The fix: Earshot now checks whether the microphone is open.",
            "Run the install script once, then restart the app.",
            "I found the cause: the highlight jumped to a later copy of the word.",
            "Use ⌃⌥D to start dictation, or the 🎤 key.",
            "Find the line starting with linux. Near the end you'll see ro.",
        ] {
            XCTAssertFalse(TextPrep.isTechnical(line), line)
        }
    }

    func testPiecesHandleTechnicalLines() {
        let text = "Here is the fix.\ngit add -A\ngit commit -m \"x\"\nThat's all."
        XCTAssertEqual(TextPrep.pieces(text, technical: .skip).map(\.text), ["Here is the fix.", "Code.", "That's all."])
        let fast = TextPrep.pieces(text, technical: .fast)
        XCTAssertEqual(fast.map(\.technical), [false, true, true, false])
        XCTAssertEqual(TextPrep.speakableCode("cat /Users/naman/app/Sources/Earshot/HUD.swift"), "cat HUD.swift")
    }
}

final class SymbolTests: XCTestCase {
    func testKeysAndArrowsAreSpoken() {
        XCTAssertEqual(TextPrep.speakableSymbols("Hold ⌃⌥D"), "Hold Control Option D")
        XCTAssertEqual(TextPrep.speakableSymbols("Settings → Reading"), "Settings to Reading")
        XCTAssertEqual(TextPrep.speakableSymbols("speed is 2.5× now"), "speed is 2.5 times now")
        XCTAssertEqual(TextPrep.speakableSymbols("4 × 2 taps"), "4 by 2 taps")
        XCTAssertEqual(TextPrep.clean("• First point"), "First point")
    }
}

final class ChatLabelTests: XCTestCase {
    func testHiddenHeadingIsNotReadTwice() {
        XCTAssertEqual(TextPrep.clean("Claude responded: The watcher lost its connection.\nThe watcher lost its connection. Checking now."),
                       "The watcher lost its connection. Checking now.")
    }
}

final class SwipeIsNotTapTests: XCTestCase {
    /// Fingers landing one by one, sliding fast across, lifting one by one — a
    /// desktop swipe. All four are down only briefly, at the end of the slide.
    func testFastFourFingerSwipeIsNotATap() {
        var r = TapRecognizer()
        r.maxTaps = [4: 1]
        var out: [TrackpadTap] = []
        func frame(_ t: Double, _ xs: [Double], dx: Double) {
            out += r.feed(.init(time: t, points: xs.map { CGPoint(x: $0 + dx, y: 0.5) }))
        }
        frame(0.00, [0.30], dx: 0)
        frame(0.04, [0.30, 0.35, 0.40], dx: 0.12)
        frame(0.06, [0.30, 0.35, 0.40], dx: 0.20)
        frame(0.08, [0.30, 0.35, 0.40, 0.45], dx: 0.27)
        frame(0.10, [0.30, 0.35, 0.40, 0.45], dx: 0.28)
        frame(0.12, [0.30, 0.35, 0.40], dx: 0.33)
        out += r.feed(.init(time: 0.16, points: []))
        out += r.tick(now: 1)
        XCTAssertTrue(out.isEmpty, "a swipe was taken for \(out)")
    }

    func testRealFourFingerTapStillWorks() {
        var r = TapRecognizer()
        r.maxTaps = [4: 1]
        var out: [TrackpadTap] = []
        out += r.feed(.init(time: 0.00, points: [0.30, 0.35, 0.40].map { CGPoint(x: $0, y: 0.5) }))
        out += r.feed(.init(time: 0.03, points: [0.30, 0.35, 0.40, 0.45].map { CGPoint(x: $0, y: 0.5) }))
        out += r.feed(.init(time: 0.10, points: [0.301, 0.351, 0.401, 0.451].map { CGPoint(x: $0, y: 0.5) }))
        out += r.feed(.init(time: 0.15, points: []))
        out += r.tick(now: 1)
        XCTAssertEqual(out, [TrackpadTap(fingers: 4, taps: 1)])
    }
}

final class ShortenIDTests: XCTestCase {
    func testIDsAreSaidBriefly() {
        XCTAssertEqual(TextPrep.shortenIDs("merged: Naman503/platform#106 · CI"), "merged: number 106 · CI")
        XCTAssertEqual(TextPrep.shortenIDs("squash commit 3447372. CI now"), "squash commit. CI now")
        XCTAssertEqual(TextPrep.shortenIDs("its own port (127.0.0.1:32768), so"), "its own port (a local address), so")
        XCTAssertEqual(TextPrep.shortenIDs("gh secret set CI_BILLING_TOKEN -R x"), "gh secret set CI billing token -R x")
        XCTAssertEqual(TextPrep.shortenIDs("token ghp_A1b2C3d4E5f6G7h8I9j0K1l2M3 here"), "token a key here")
        XCTAssertEqual(TextPrep.shortenIDs("default 90% of 2,000 and 5432"), "default 90% of 2,000 and 5432")
    }
}

final class ChangeSummaryTests: XCTestCase {
    func testFileChangeCardIsDropped() {
        let text = "Updating the docs.\nChanged 3 files\nci-runner.py 145 additions, 212 deletions\nSee all 296 additions, 290 deletions\nDone."
        XCTAssertEqual(TextPrep.pieces(text, technical: .fast).map(\.text), ["Updating the docs.", "Done."])
    }
}

final class ModNoticeTests: XCTestCase {
    func testModNoticeIsDropped() {
        let text = "Tests pass.\nsession-board\nreloaded (8 hooks: session.start, tool.call)\nThe same-file check is now silent."
        XCTAssertEqual(TextPrep.pieces(text, technical: .fast).map(\.text), ["Tests pass.", "The same-file check is now silent."])
    }
}

final class ProseAboutNoticesTests: XCTestCase {
    /// Sentences that quote a notice or a change card are prose and must be read.
    func testLinesQuotingNoticesAreKept() {
        let lines = [
            "Claude Code’s file-change summary (“Changed 3 files”, “145 additions, 212 deletions”, “See all”)",
            "mod notices like “session-board reloaded (8 hooks: …)”",
            "File names inside sentences are now read with proper spacing (“edited ci-runner.py”, not “editedci-runner.py145”).",
        ]
        XCTAssertEqual(TextPrep.pieces(lines.joined(separator: "\n"), technical: .fast).filter { !$0.technical }.count >= 3, true)
        for l in lines { XCTAssertFalse(TextPrep.isChangeSummary(l), l) }
    }
}

final class SmartSkippingTests: XCTestCase {
    func testLongPathsBecomeFileNames() {
        XCTAssertEqual(TextPrep.shortenPaths("I changed /Users/me/project/Sources/App/Reader.swift today."),
                       "I changed Reader.swift today.")
        XCTAssertEqual(TextPrep.shortenPaths("See ~/Library/Logs/Earshot/earshot.log for it"), "See earshot.log for it")
    }

    func testDatesWebAddressesAndSlashesInProseAreKept() {
        for text in ["Due 12/05/2026 at noon", "yes and/or no", "https://example.com/a/b/c", "a short app/Sources path"] {
            XCTAssertEqual(TextPrep.shortenPaths(text), text)
        }
    }

    func testPathOptionCanBeTurnedOff() {
        var o = TextPrep.Options()
        o.shortenPaths = false
        XCTAssertTrue(TextPrep.clean("Open /Users/me/a/b/c.txt now", options: o).contains("/Users/me/a/b/c.txt"))
        XCTAssertEqual(TextPrep.clean("Open /Users/me/a/b/c.txt now"), "Open c.txt now")
    }

    func testSilentModeDropsCodeWithoutAWord() {
        let text = "Here is the fix.\ngit commit -m \"x\"\nnpm run build\nThat's all."
        XCTAssertEqual(TextPrep.pieces(text, technical: .silent).map(\.text), ["Here is the fix.", "That's all."])
    }
}

final class ResumePlacesTests: XCTestCase {
    func testCarriesOnFromWhereItStopped() {
        var r = ResumePlaces()
        let key = ResumePlaces.key(for: ["a", "b", "c", "d", "e"])
        r.remember(key, index: 2, total: 5)
        XCTAssertEqual(r.place(for: key, total: 5), 2)
        r.forget(key)
        XCTAssertNil(r.place(for: key, total: 5))
    }

    func testIgnoresTheStartTheEndAndShortTexts() {
        var r = ResumePlaces()
        r.remember("k", index: 0, total: 10); XCTAssertNil(r.place(for: "k", total: 10))
        r.remember("k", index: 9, total: 10); XCTAssertNil(r.place(for: "k", total: 10))
        r.remember("k", index: 1, total: 3); XCTAssertNil(r.place(for: "k", total: 3))
        r.remember("k", index: 4, total: 10); XCTAssertEqual(r.place(for: "k", total: 10), 4)
        r.remember("k", index: 0, total: 10); XCTAssertNil(r.place(for: "k", total: 10), "stopping at the start forgets the old place")
    }

    func testOldPlacesExpireAndTheListStaysSmall() {
        var r = ResumePlaces()
        let old = Date(timeIntervalSinceNow: -8 * 86_400)
        r.remember("old", index: 3, total: 10, now: old)
        XCTAssertNil(r.place(for: "old", total: 10))
        for i in 0..<70 { r.remember("k\(i)", index: 2, total: 10, now: Date(timeIntervalSinceNow: Double(i))) }
        XCTAssertEqual(r.places.count, 60)
        XCTAssertNil(r.places["old"])
        XCTAssertNotNil(r.places["k69"])
    }

    func testKeyIsStableAndTellsTextsApart() {
        XCTAssertEqual(ResumePlaces.key(for: ["Hello there.", "Bye."]), ResumePlaces.key(for: ["Hello there.", "Bye."]))
        XCTAssertNotEqual(ResumePlaces.key(for: ["Hello there.", "Bye."]), ResumePlaces.key(for: ["Hello there. Bye."]))
        XCTAssertNotEqual(ResumePlaces.key(for: ["a", "b"]), ResumePlaces.key(for: ["a", "c"]))
    }
}

final class ChatNoiseTests: XCTestCase {
    func testStatusLinesAndRelativeTimesAreNotRead() {
        XCTAssertNil(TextDiff.speakable("ThinkingrunningThinking", typed: nil))
        XCTAssertNil(TextDiff.speakable("57 minutes ago\nUndo\nReceived a message, ran 2 commands", typed: nil))
        XCTAssertEqual(TextDiff.speakable("Thinking…\nThe deploy finished and all checks passed.\n2 minutes ago", typed: nil),
                       "The deploy finished and all checks passed.")
        XCTAssertEqual(TextDiff.speakable("Thinking about it more, the second plan is better.", typed: nil),
                       "Thinking about it more, the second plan is better.")
    }
}

final class ChatFooterTests: XCTestCase {
    func testTimeLineMeansTheReplyIsFinished() {
        XCTAssertEqual(ChatFooter.age(of: "just now"), 0)
        XCTAssertEqual(ChatFooter.age(of: "40 seconds ago"), 0)
        XCTAssertEqual(ChatFooter.age(of: "5 minutes ago"), 5)
        XCTAssertEqual(ChatFooter.age(of: "an hour ago"), 60)
        XCTAssertEqual(ChatFooter.age(of: "2 hours ago"), 120)
        XCTAssertEqual(ChatFooter.age(of: "3 days ago"), 4320)
    }

    func testStatusRowsAndProseAreNotATime() {
        for line in ["Thinking", "Ran 2 commands", "It was fixed 5 minutes ago by the deploy.", ""] {
            XCTAssertNil(ChatFooter.age(of: line), line)
        }
    }

    func testSplitTakesTheTimeOffTheEnd() {
        let done = ChatFooter.split("The plan is written.\nYes, start\n\n58 minutes ago")
        XCTAssertEqual(done.age, 58)
        XCTAssertEqual(done.body, "The plan is written.\nYes, start")
        XCTAssertNil(ChatFooter.split("Reading files\nrunning").age)
    }
}

final class ChatFinalTests: XCTestCase {
    func testLastMessageAfterToolRows() {
        let picked = ChatFinal.pick([
            ("Claude responded", true),
            ("Next, the caches:", false),
            ("Ran 2 commands", false),
            ("Your Mac now has 28 GB free.\nClearing old jobs would free more.", false),
        ])
        XCTAssertEqual(picked.final, "Your Mac now has 28 GB free.\nClearing old jobs would free more.")
        XCTAssertNil(picked.age)
    }

    func testSkipsNotesAndCardsAfterTheMessage() {
        let picked = ChatFinal.pick([
            ("The server is healthy.", false),
            ("session-board its classic.Stop hook was skipped. \"x\" runs first and sent the event on past it.", false),
            ("Message from nested session R & worldwide plan", false),
            ("Background task stopped· Background shell command didn't finish", false),
        ])
        XCTAssertEqual(picked.final, "The server is healthy.")
    }

    func testFooterGivesAgeButIsNotTheMessage() {
        let picked = ChatFinal.pick([
            ("I've added it. Dubber now checks each new video.", false),
            ("Dubber checks every video.\nRe-dub it?\nYes, re-dub it\nNot now\n5 minutes ago", false),
        ], footer: true)
        XCTAssertEqual(picked.final, "I've added it. Dubber now checks each new video.")
        XCTAssertEqual(picked.age, 5)
    }

    func testFooterIsReadWhenNothingElseIs() {
        let picked = ChatFinal.pick([("Claude responded", true), ("Ran 3 commands", false), ("All done.\nJust now", false)], footer: true)
        XCTAssertEqual(picked.final, "All done.")
        XCTAssertEqual(picked.age, 0)
    }

    func testNothingAfterYourOwnMessage() {
        let picked = ChatFinal.pick([("An older answer.", false), ("You said: do the next thing", true), ("Ran a command", false)])
        XCTAssertEqual(picked.final, "")
    }

    func testToolRows() {
        for row in ["Ran 2 commands", "Read s3.png", "Edited 3 files", "Used project-memory", "Compacted session · from 367.7K tokens", "Suggested task Story Factory"] {
            XCTAssertTrue(ChatFinal.isToolRow(row), row)
        }
        for text in ["Running the tests now.", "Ready when you are.", "Reading the log showed two problems, and both are fixed now."] {
            XCTAssertFalse(ChatFinal.isToolRow(text), text)
        }
    }
}

final class SessionTranscriptTests: XCTestCase {
    private func line(_ type: String, _ content: String, stop: String? = nil, id: String = "m1", extra: String = "") -> String {
        #"{"type":"\#(type)","message":{"id":"\#(id)","content":\#(content)\#(stop.map { #","stop_reason":"\#($0)""# } ?? "")}\#(extra)}"#
    }

    func testFinishedTurn() {
        let tail = [
            #"{"type":"custom-title","customTitle":"🔄 Make Story Factory fully Mac-free (Kaggle)"}"#,
            line("user", #""do it""#),
            line("assistant", #"[{"type":"tool_use","name":"Bash"}]"#, stop: "tool_use", id: "a"),
            line("user", #"[{"type":"tool_result","content":"ok"}]"#),
            line("assistant", #"[{"type":"text","text":"All done."}]"#, stop: "end_turn", id: "b"),
            #"{"type":"system","subtype":"stop_hook_summary"}"#,
        ].joined(separator: "\n")
        let parsed = SessionTranscript.parse(tail: tail)
        XCTAssertEqual(parsed.title, "🔄 Make Story Factory fully Mac-free (Kaggle)")
        XCTAssertEqual(parsed.state, .finished(id: "b", text: "All done."))
    }

    func testWorkingAfterNewPromptAndDuringTools() {
        let done = line("assistant", #"[{"type":"text","text":"Done."}]"#, stop: "end_turn")
        XCTAssertEqual(SessionTranscript.parse(tail: done + "\n" + line("user", #""next""#)).state, .working)
        XCTAssertEqual(SessionTranscript.parse(tail: done + "\n" + line("assistant", #"[{"type":"tool_use"}]"#, stop: "tool_use", id: "c")).state, .working)
    }

    func testTurnsThatStoppedWithoutAnAnswer() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000), at = #","timestamp":"\#(t0.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))""#
        func open(_ lines: [String], after s: TimeInterval) -> String? {
            SessionTranscript.open(tail: lines.joined(separator: "\n"), now: t0.addingTimeInterval(s)).map { "\($0.isStopped) \($0.text)" }
        }
        let done = line("assistant", #"[{"type":"text","text":"Done."}]"#, stop: "end_turn"), ask = line("user", #""next""#, extra: at)
        XCTAssertEqual(open([done], after: 0), "false Done.")
        // Held back by a safety filter: nothing more ever comes.
        XCTAssertNil(open([done, ask], after: 60))
        XCTAssertEqual(open([done, ask], after: 700), "true ")
        // A tool at work, or a question on its screen, may take as long as it likes.
        let tool = line("assistant", #"[{"type":"tool_use","id":"t1"}]"#, stop: "tool_use", id: "c", extra: at)
        XCTAssertNil(open([ask, tool], after: 9000))
        XCTAssertEqual(open([ask, tool, line("user", #"[{"type":"tool_result","tool_use_id":"t1"}]"#, extra: at)], after: 9000), "true ")
        // Stopped by the user or an error: at once.
        let part = line("assistant", #"[{"type":"text","text":"So far"}]"#, stop: "tool_use", id: "d", extra: at)
        XCTAssertEqual(open([ask, part, line("user", #"[{"type":"text","text":"[Request interrupted by user]"}]"#, extra: at)], after: 1), "true So far")
        XCTAssertEqual(open([ask, line("assistant", #"[{"type":"text","text":"API Error"}]"#, stop: "stop_sequence", id: "e", extra: at + #","isApiErrorMessage":true"#)], after: 1), "true API Error")
        XCTAssertNil(open([ask, part, line("user", #""go on""#, extra: at)], after: 1))
    }

    func testSubagentLinesAndCutFirstLineAreIgnored() {
        let tail = "tent\":\"cut line\"}\n"
            + line("assistant", #"[{"type":"text","text":"Real answer."}]"#, stop: "end_turn", id: "x") + "\n"
            + line("assistant", #"[{"type":"tool_use"}]"#, stop: "tool_use", id: "y", extra: #","isSidechain":true"#)
        XCTAssertEqual(SessionTranscript.parse(tail: tail, partial: true).state, .finished(id: "x", text: "Real answer."))
    }

    func testSpeakableMarkdown() {
        let md = "## Result\n\n**Fixed** the `parser`. See [the PR](https://x.y/1).\n\n| Item | Size |\n|---|---|\n| Logs | 2 GB |\n\n```bash\nrm -rf x\n```\n- one\n2. two"
        XCTAssertEqual(SessionTranscript.speakable(md), "Result\nFixed the parser. See the PR.\nItem, Size\nLogs: 2 GB.\n(code block)\none\ntwo")
    }

    func testShortName() {
        XCTAssertEqual(SessionTranscript.shortName("🔄 Make Story Factory fully Mac-free (Kaggle + LLM fallbacks)"), "Make Story Factory fully")
        XCTAssertEqual(SessionTranscript.shortName("✅ Mac storage cleanup"), "Mac storage cleanup")
        XCTAssertEqual(SessionTranscript.shortName("💬"), "A session")
    }
}

final class InsightsTests: XCTestCase {
    private var cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Kolkata")!; return c }()
    private func at(_ day: Int, _ hour: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: 10))! }
    private func rec(_ day: Int, _ hour: Int, secs: Double, words: Int, done: Bool = true, kind: ListenKind = .page, app: String = "Claude") -> ListenRecord {
        ListenRecord(start: at(day, hour), seconds: secs, words: words, totalWords: words, finished: done, kind: kind, app: app, speed: 2.4, skips: 0)
    }

    func testKinds() {
        XCTAssertEqual(ListenKind.of(source: "web text markers"), .page)
        XCTAssertEqual(ListenKind.of(source: "notification"), .notification)
        XCTAssertEqual(ListenKind.of(source: "queue"), .claudeReply)
        XCTAssertEqual(ListenKind.of(source: "auto-read page"), .autoRead)
        XCTAssertEqual(ListenKind.of(source: "summary"), .summary)
        XCTAssertNil(ListenKind.of(source: "cue"))
        XCTAssertNil(ListenKind.of(source: "muted test"))
    }

    func testTotalsAndSavedTime() {
        let t = Insights.totals([rec(9, 10, secs: 60, words: 476), rec(9, 11, secs: 30, words: 0, done: false)])
        XCTAssertEqual(t.readings, 2)
        XCTAssertEqual(t.finished, 1)
        XCTAssertEqual(t.readingSeconds, 120, accuracy: 0.01)  // 476 words at 238 wpm
        XCTAssertEqual(t.savedSeconds, 30, accuracy: 0.01)
        XCTAssertEqual(t.listeningWPM!, 317.3, accuracy: 0.1)
    }

    func testDaysHoursAppsStreaks() {
        let i = Insights([rec(5, 9, secs: 10, words: 50), rec(7, 9, secs: 20, words: 80, app: "Brave Browser"),
                          rec(8, 22, secs: 30, words: 90), rec(9, 9, secs: 40, words: 100)], calendar: cal)
        let days = i.days(5, now: at(9, 20))
        XCTAssertEqual(days.count, 5)
        XCTAssertEqual(days.map(\.totals.readings), [1, 0, 1, 1, 1])
        XCTAssertEqual(i.hours(i.records)[9].totals.readings, 3)
        XCTAssertEqual(i.apps(i.records).first?.name, "Claude")
        XCTAssertEqual(i.streaks(now: at(9, 20)).current, 3)
        XCTAssertEqual(i.streaks(now: at(10, 8)).current, 3)  // nothing yet today: still counts to yesterday
        XCTAssertEqual(i.streaks(now: at(9, 20)).longest, 3)
    }

    func testDuration() {
        XCTAssertEqual(Insights.duration(42), "42 s")
        XCTAssertEqual(Insights.duration(720), "12 min")
        XCTAssertEqual(Insights.duration(3900), "1 h 05 min")
    }
}

final class HookNoteTests: XCTestCase {
    func testDropsHookNotes() {
        let glued = "Both are the normal retry path.\nsession-boardits classic.Stop hook was skipped. \"cc-plugin-sec-default\" runs first and sent the event on past it.\nNext paragraph."
        XCTAssertEqual(TextPrep.clean(glued), "Both are the normal retry path.\nNext paragraph.")
        let ownLine = "Done.\nsession-board\nits classic.Stop hook was skipped. \"cc-plugin-sec-default\" runs first and sent the\nevent on past it.\nShall I go on?"
        XCTAssertEqual(TextPrep.clean(ownLine), "Done.\nShall I go on?")
        let spaced = "project-memory its classic.PostCompact hook was skipped. \"cc-plugin-sec-default\" runs first and sent the event on past it."
        XCTAssertEqual(TextPrep.clean(spaced), "")
        XCTAssertEqual(TextPrep.clean("The hook ran fine."), "The hook ran fine.")
        // Same line as the reply's paragraph: only the note goes.
        let inline = "Both are the normal retry path, not real failures. session-boardits classic.Stop hook was skipped. “cc-plugin-sec-default” runs first and sent the event on past it. Shall I go on?"
        XCTAssertEqual(TextPrep.clean(inline), "Both are the normal retry path, not real failures. Shall I go on?")
        let cut = "Both are fine. session-boardits classic.Stop hook was skipped. \"cc-plugin-sec"
        XCTAssertEqual(TextPrep.clean(cut), "Both are fine. \"cc-plugin-sec")
        XCTAssertEqual(TextPrep.clean("Real failures.session-boardits classic.Stop hook was skipped. Next."), "Real failures. Next.")
        let other = "All good. The Stop hook was skipped by a plugin. Next step is ready."
        XCTAssertEqual(TextPrep.clean(other), "All good. Next step is ready.")
    }
}

final class CompactPromptTests: XCTestCase {
    let keep = "Keep, in full: what the user asked for and still wants, their standing rules and preferences, every decision with its reason, any question still waiting for their answer, what is done and verified versus not, open steps in order, exact file paths, branch names, ids and commands needed to go on, and errors already solved."
    let drop = "Drop raw tool output, file contents that can be read again, and dead ends beyond one line each."

    func testDropsTheUsualPrompt() {
        let full = "/compact \(keep) \(drop)"
        XCTAssertEqual(TextPrep.clean("All done.\nYou said: \(full)\n\(full)\nNext reply."), "All done.\nNext reply.")
        // The command and its text as separate elements, as the Claude app has them.
        XCTAssertEqual(TextPrep.clean("All done.\nYou said: \(full)\n/compact\n \(keep) \(drop)\nNext reply."), "All done.\nNext reply.")
        XCTAssertEqual(TextPrep.clean("All done.\n/compact\u{FFFC} \(keep) \(drop)"), "All done.")
        // Reading from either sentence, quoted, or wrapped over lines.
        XCTAssertEqual(TextPrep.clean("\(drop)\nNext reply."), "Next reply.")
        XCTAssertEqual(TextPrep.clean("Skip this too\n'\(full)'"), "Skip this too")
        XCTAssertEqual(TextPrep.clean("Done.\n" + full.replacingOccurrences(of: "in order, ", with: "in order,\n  ")), "Done.")
    }

    func testDropsOtherTypedCompacts() {
        XCTAssertEqual(TextPrep.clean("Done.\nYou said: /compact focus on the tests\n/compact focus on the tests\nOn it."), "Done.\nOn it.")
        XCTAssertEqual(TextPrep.clean("Done.\nYou said: /compact\n/compact\nOn it."), "Done.\nOn it.")
    }

    func testKeepsOrdinaryMentions() {
        for text in ["Run /compact when the session gets long.", "/compact shortens a long session.",
                     "Keep, in full: the invoice and the receipt.", "Drop raw tool output from the log."] {
            XCTAssertEqual(TextPrep.clean(text), text)
        }
    }
}

final class ShortNameTests: XCTestCase {
    func testAmpersand() { XCTAssertEqual(SessionTranscript.shortName("⏳ 🔄 R & worldwide plan"), "R and worldwide plan") }
}

final class AutomaticTurnTests: XCTestCase {
    func testOrigins() {
        XCTAssertFalse(SessionTranscript.isAutomatic(["origin": ["kind": "human"], "message": ["content": "hi"]]))
        XCTAssertTrue(SessionTranscript.isAutomatic(["origin": ["kind": "task-notification"], "message": ["content": "x"]]))
        XCTAssertTrue(SessionTranscript.isAutomatic(["origin": ["kind": "peer"], "isMeta": true, "message": ["content": "x"]]))
        XCTAssertTrue(SessionTranscript.isAutomatic(["message": ["content": "<task-notification> <task-id>a</task-id>"]]))
        XCTAssertFalse(SessionTranscript.isAutomatic(["message": ["content": "Fix the bug"]]))
    }
}
