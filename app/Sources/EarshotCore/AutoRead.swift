import Foundation

/// What changed between two snapshots of a page's text.
public enum TextChange: Equatable, Sendable {
    case none
    /// New text appeared (a chat reply, a new message, an answer box).
    case inserted(String)
    /// Mostly different text: a new page.
    case replaced
}

public enum TextDiff {
    /// Compares by common prefix and suffix; good enough for "something was
    /// added somewhere" and cheap on pages of tens of thousands of characters.
    public static func change(from old: String, to new: String, minOverlap: Double = 0.3) -> TextChange {
        guard old != new else { return .none }
        let a = Array(old.unicodeScalars), b = Array(new.unicodeScalars)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        let kept = prefix + suffix
        if !old.isEmpty, Double(kept) < Double(max(a.count, b.count)) * minOverlap { return .replaced }
        guard b.count - suffix > prefix else { return .none }  // only deletions
        // Widen to whole lines so a reply isn't cut mid-word.
        var start = prefix, end = b.count - suffix
        while start > 0, b[start - 1] != "\n" { start -= 1 }
        if end > start, b[end - 1] == "\n" {
            end -= 1  // already ends on a line break
        } else {
            while end < b.count, b[end] != "\n" { end += 1 }
        }
        var s = String.UnicodeScalarView()
        s.append(contentsOf: b[start..<end])
        return .inserted(String(s))
    }

    /// Lines of UI chrome that chat apps add next to a reply.
    static let chrome: Set<String> = [
        "copy", "share", "retry", "edit", "like", "dislike", "good response", "bad response", "regenerate",
        "read aloud", "more actions", "thumbs up", "thumbs down", "reply", "react", "delivered", "seen", "sent",
    ]

    /// Inserted text minus what the user typed and minus UI chrome; nil when
    /// nothing worth reading is left.
    public static func speakable(_ inserted: String, typed: String?, minLength: Int = 12) -> String? {
        var text = inserted
        if let typed, typed.count >= 4 { text = text.replacingOccurrences(of: typed, with: "\n") }
        let noise = [
            #"^\d{1,2}:\d{2}(\s?[AaPp][Mm])?$"#,  // timestamps
            // "5 minutes ago", "just now"
            #"^((\d+|an?) (seconds?|minutes?|hours?|days?) ago|just now|now|yesterday)$"#,
            // agent status rows under a reply
            #"^(Received a message|Load earlier messages|Loading\.\.\.|Undo|Show more|Show less)\b"#,
            // progress words, alone or run together ("ThinkingrunningThinking")
            #"^((thinking|running|working|writing|searching|reading)[\s.…]*)+$"#,
        ]
        func isNoise(_ line: String) -> Bool {
            if chrome.contains(line.lowercased()) { return true }
            return noise.contains { line.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        }
        let lines: [String] = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isNoise($0) }
        let joined = lines.joined(separator: "\n")
        return joined.count >= minLength ? joined : nil
    }
}

/// What a chat's message list says about its latest reply.
public enum ChatFooter {
    /// Minutes since the reply finished, from the time line a chat puts under a
    /// finished reply ("just now", "5 minutes ago", "2 hours ago"); nil when
    /// the line isn't such a time (the reply is still being worked on).
    public static func age(of line: String) -> Int? {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        if t == "just now" || t == "now" { return 0 }
        guard let re = try? NSRegularExpression(pattern: #"^(\d+|an?) (second|minute|hour|day)s? ago$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let nr = Range(m.range(at: 1), in: t), let ur = Range(m.range(at: 2), in: t) else { return nil }
        let n = Int(t[nr]) ?? 1
        switch t[ur] {
        case "second": return 0
        case "minute": return n
        case "hour": return n * 60
        default: return n * 1440
        }
    }

    /// Splits the text under the last reply into its lines without the time
    /// line; `age` is nil when no time line ends it.
    public static func split(_ text: String) -> (body: String, age: Int?) {
        var lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = lines.last, let age = age(of: last) else { return (lines.joined(separator: "\n"), nil) }
        lines.removeLast()
        return (lines.joined(separator: "\n"), age)
    }
}

/// Picks the message worth reading from the end of a chat's message list.
public enum ChatFinal {
    /// Rows that aren't the reply itself: tool summaries, notes from other sessions.
    public static func isToolRow(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("Message from nested session") || t.hasPrefix("Compacted session") || t.hasPrefix("Background task")
            || t.hasPrefix("Suggested task") || t.hasPrefix("Suggesting task") { return true }
        // A plugin's notice ("x: its Stop hook was skipped…"), whatever follows it.
        if t.prefix(160).contains("hook was skipped") { return true }
        guard t.count <= 240 else { return false }
        return t.range(of: #"^(Ran|Read|Edited|Used|Searched|Wrote|Created|Fetched|Listed|Viewed|Updated|Loaded|Called|Thought|Opened|Deleted|Found)\b"#, options: .regularExpression) != nil
    }

    /// `items` are the last blocks of the list, oldest first; `article` marks
    /// headings ("Claude responded", "You said"). Returns the latest reply's
    /// final message ("" when the last thing is your own message or only tool
    /// rows) and its age in minutes when a time line shows.
    /// With `footer`, the last item is the box under the reply (a recap,
    /// buttons, a time): it gives the age, and is read only if nothing else is.
    public static func pick(_ items: [(text: String, article: Bool)], footer: Bool = false) -> (final: String, age: Int?) {
        var age: Int?
        var fallback = ""
        for (index, item) in items.enumerated().reversed() {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if footer, index == items.count - 1 {
                let f = ChatFooter.split(text)
                age = f.age
                fallback = f.body
                continue
            }
            if item.article {
                // Your own message: whatever came before it is an older turn.
                if text.hasPrefix("You said") { break }
                continue
            }
            let footer = ChatFooter.split(text)
            if let a = footer.age {
                // A time row, alone or under a recap box; the message is above.
                if age == nil { age = a }
                if fallback.isEmpty { fallback = footer.body }
                continue
            }
            if isToolRow(text) { continue }
            return (text, age)
        }
        return (fallback, age)
    }
}

/// What to do on a newly opened page.
public enum NewPageAction: String, CaseIterable, Codable, Sendable {
    case nothing, firstParagraph, summary

    public var title: String {
        switch self {
        case .nothing: "Nothing"
        case .firstParagraph: "Read the top answer / first paragraph"
        case .summary: "Read a short summary"
        }
    }
}

/// A site (by host) or app (pattern "app:Name") to auto-read.
public struct AutoReadRule: Codable, Hashable, Sendable, Identifiable {
    public var pattern: String
    public var enabled: Bool
    public var newContent: Bool
    public var newPage: NewPageAction
    public var id: String { pattern }

    public init(pattern: String, enabled: Bool, newContent: Bool, newPage: NewPageAction) {
        self.pattern = pattern; self.enabled = enabled; self.newContent = newContent; self.newPage = newPage
    }

    public func matches(host: String?, app: String) -> Bool {
        if pattern.hasPrefix("app:") { return String(pattern.dropFirst(4)).caseInsensitiveCompare(app) == .orderedSame }
        guard let host = host?.lowercased() else { return false }
        let p = pattern.lowercased()
        return host == p || host.hasSuffix("." + p)
    }

    /// The most specific enabled rule that matches.
    public static func match(_ rules: [AutoReadRule], host: String?, app: String) -> AutoReadRule? {
        rules.filter { $0.enabled && $0.matches(host: host, app: app) }.max { $0.pattern.count < $1.pattern.count }
    }

    public static let defaults: [AutoReadRule] = [
        AutoReadRule(pattern: "google.com", enabled: true, newContent: false, newPage: .firstParagraph),
        AutoReadRule(pattern: "chatgpt.com", enabled: false, newContent: true, newPage: .nothing),
        AutoReadRule(pattern: "gemini.google.com", enabled: false, newContent: true, newPage: .nothing),
        AutoReadRule(pattern: "claude.ai", enabled: false, newContent: true, newPage: .nothing),
        AutoReadRule(pattern: "web.whatsapp.com", enabled: false, newContent: true, newPage: .nothing),
    ]
}
