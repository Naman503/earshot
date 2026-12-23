import EarshotCore
import Foundation
import os

/// What Earshot did and when, in ~/Library/Logs/Earshot/earshot.log. Words from
/// the screen, titles and names only go in through `quote`.
enum Log {
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot")

    static let url = folder.appendingPathComponent("earshot.log")

    /// The whole text of the latest reading, kept only while `keepsText`.
    static let lastRead = folder.appendingPathComponent("last-read.txt")

    private static let queue = DispatchQueue(label: "earshot.log", qos: .utility)
    nonisolated(unsafe) private static let file = LogFile(url: url)  // only used on `queue`

    /// Words from the screen may go in the log: on while chasing a problem, or
    /// in a test build. Never saved, so only the switch in Settings can turn it
    /// on (not another program, through the preferences) and it's off again at
    /// the next start.
    static var keepsText: Bool {
        get { keeps.withLock { $0 } }
        set {
            keeps.withLock { $0 = newValue }
            if !newValue { try? FileManager.default.removeItem(at: lastRead) }
        }
    }
    #if TEST_COMMANDS
    private static let keeps = OSAllocatedUnfairLock(initialState: true)
    #else
    private static let keeps = OSAllocatedUnfairLock(initialState: false)
    #endif

    /// `text` for a log line: only its length, unless `keepsText`.
    static func quote(_ text: some StringProtocol, _ max: Int = 40) -> String {
        keepsText ? "“\(text.prefix(max))”" : "[\(text.count) chars]"
    }

    /// An error from another program, which may name the text it was given.
    static func error(_ text: String) -> String { keepsText ? text : LogText.withoutContent(text) }

    static func write(_ message: String) {
        let now = Date()
        queue.async { file.append(message, at: now) }
    }
}
