import XCTest
@testable import EarshotCore

final class ReplySummaryTests: XCTestCase {
    private func line(_ id: String, _ text: String, end: Bool) -> String {
        let obj: [String: Any] = ["type": "assistant", "message": ["id": id, "stop_reason": end ? "end_turn" : "tool_use",
                                  "content": [["type": "text", "text": text]]]]
        return String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
    }

    func testFindsTheWholeReplyFromAParagraph() {
        let tail = [line("a", "Working on it.", end: false),
                    line("b", "**Fixed** the flicker in Wingbar 0.2.12.\n\nThe cause was the order of two macOS messages when you switch apps.", end: true),
                    line("c", "Something else entirely, about Earshot and its summaries of replies.", end: true)].joined(separator: "\n")
        let replies = ReplySummary.replies(inTail: tail)
        XCTAssertEqual(replies.map(\.id), ["a", "b", "c"]) // notes between tool calls count too
        // As the window shows it: no markdown, different spacing.
        let hit = ReplySummary.reply(containing: "The cause was the order of two macOS messages when you switch apps.", in: replies)
        XCTAssertEqual(hit?.id, "b")
        XCTAssertNil(ReplySummary.reply(containing: "A paragraph that was never in any reply at all.", in: replies))
    }

    func testFactCheck() {
        let source = "Released Wingbar 0.2.12 (commit fb83612). Average CPU went from 1.8% to 0.5%; 37 tests pass. See LeftWingController.swift."
        XCTAssertEqual(ReplySummary.unsupportedFacts(in: "You got Wingbar 0.2.12: CPU dropped from 1.8% to 0.5% and all 37 tests pass.", source: source), [])
        XCTAssertEqual(ReplySummary.unsupportedFacts(in: "The fix is in LeftWingController.swift and three tests were added.", source: source), [])
        XCTAssertEqual(ReplySummary.unsupportedFacts(in: "Wingbar 0.2.13 is out.", source: source), ["0.2.13"])
        XCTAssertEqual(ReplySummary.unsupportedFacts(in: "Now 15 tests pass.", source: "Now 150 tests pass."), ["15"])
        XCTAssertEqual(ReplySummary.unsupportedFacts(in: "Edit Settings.swift next.", source: source), ["Settings.swift"])
    }
}
