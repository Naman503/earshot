import Foundation

/// One line of a voice conversation as it's shown and kept on this Mac.
public struct TalkRecord: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case you, claude
        /// What a task or a chat came back with, in full.
        case found
        /// What's being done.
        case step
    }
    public let id: UUID, time: Date, kind: Kind, text: String
    /// The session it's about, to open it.
    public let session: String?

    public init(_ kind: Kind, _ text: String, session: String? = nil, time: Date = Date()) {
        id = UUID()
        self.time = time
        self.kind = kind
        self.text = text
        self.session = session
    }

    /// As a line of the conversation's file.
    public var line: Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return ((try? e.encode(self)) ?? Data()) + Data([0x0A])
    }

    /// (A line that was cut off is left out.)
    public static func read(_ file: Data) -> [TalkRecord] {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return file.split(separator: 0x0A).compactMap { try? d.decode(TalkRecord.self, from: Data($0)) }
    }

    /// What the work session does with one of its tools, in plain words.
    public static func step(tool: String, input: [String: Any]) -> String? {
        func s(_ key: String) -> String { String((input[key] as? String ?? "").prefix(120)) }
        // With its folder: there are many files called README.md.
        let file = (input["file_path"] as? String ?? "").split(separator: "/").suffix(2).joined(separator: "/")
        switch tool {
        case "Read": return "Reading \(file)"
        case "Grep": return "Searching the files for “\(s("pattern"))”"
        case "Glob": return "Looking for files like \(s("pattern"))"
        case "WebSearch": return "Searching the web for “\(s("query"))”"
        default: return nil
        }
    }
}
