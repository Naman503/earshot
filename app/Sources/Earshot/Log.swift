import EarshotCore
import Foundation

/// What Earshot did and when, in ~/Library/Logs/Earshot/earshot.log.
enum Log {
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot")

    static let url = folder.appendingPathComponent("earshot.log")

    private static let queue = DispatchQueue(label: "earshot.log", qos: .utility)
    nonisolated(unsafe) private static let file = LogFile(url: url)  // only used on `queue`

    static func write(_ message: String) {
        let now = Date()
        queue.async { file.append(message, at: now) }
    }
}
