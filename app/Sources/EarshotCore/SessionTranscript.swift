import Foundation

/// Reads the tail of a Claude session transcript (the .jsonl files Claude
/// keeps under ~/.claude/projects): the session's title and whether its
/// latest turn has finished, with the closing message.
public enum SessionTranscript {
    public enum State: Equatable, Sendable {
        /// Nothing to say (no reply in the part that was read).
        case unknown
        /// A turn is in progress (you sent something, or tools are running).
        case working
        /// The latest turn ended with this message.
        case finished(id: String, text: String)
    }

    /// `tail` is the end of the file; its first line may be cut and is skipped
    /// when `partial` is set.
    /// `automatic`: the latest turn wasn't started by you but by the session's
    /// own background work (a monitor event, a finished task, a message from
    /// another session, a scheduled wake-up). Those turns are progress notes,
    /// not "your reply is ready".
    public static func parse(tail: String, partial: Bool = false) -> (title: String?, state: State, automatic: Bool) {
        var reader = Reader()
        var lines = tail.split(separator: "\n", omittingEmptySubsequences: true)
        if partial, !lines.isEmpty { lines.removeFirst() }
        for line in lines { reader.add(line: Data(line.utf8)) }
        return (reader.title, reader.state, reader.automatic)
    }

    /// What can be answered in a session now: its last answer, or what there is of one that stopped
    /// before its end. nil: it's working, or waits for an answer on its own screen.
    public static func open(tail: String, partial: Bool = false, now: Date = Date()) -> (text: String, isStopped: Bool)? {
        var reader = Reader()
        var lines = tail.split(separator: "\n", omittingEmptySubsequences: true)
        if partial, !lines.isEmpty { lines.removeFirst() }
        for line in lines { reader.add(line: Data(line.utf8)) }
        if case .finished(_, let text) = reader.state { return (text, false) }
        return reader.isStopped(at: now) ? (reader.unfinished, true) : nil
    }

    /// Takes a transcript a line at a time, so a growing one is only read once.
    struct Reader {
        private(set) var title: String?, automatic = false, state = State.unknown
        private var replyID: String?, replyText: [String] = []
        /// Tools that run, or wait for a permission or an answer.
        private var tools: Set<String> = []
        private var wasCutOff = false, lastTime: String?

        var unfinished: String { replyText.joined(separator: "\n\n") }

        /// The turn ended without an answer: the user or an error stopped it, or nothing came for
        /// so long, with no tool at work, that nothing will (a reply that was held back leaves no other sign).
        func isStopped(at now: Date) -> Bool {
            guard state == .working else { return false }
            if wasCutOff { return true }
            guard tools.isEmpty, let t = lastTime.flatMap({ try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }) else { return false }
            return now.timeIntervalSince(t) > 600
        }

        mutating func add(line: Data) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { return }
            if type == "custom-title", let t = obj["customTitle"] as? String, !t.isEmpty { title = t; return }
            if type == "ai-title", title == nil, let t = obj["aiTitle"] as? String, !t.isEmpty { title = t; return }
            guard type == "assistant" || type == "user", obj["isSidechain"] as? Bool != true,
                  let message = obj["message"] as? [String: Any] else { return }
            let blocks = message["content"] as? [[String: Any]]
            lastTime = obj["timestamp"] as? String ?? lastTime
            for b in blocks ?? [] {
                if b["type"] as? String == "tool_use" { tools.insert(b["id"] as? String ?? "") }
                if b["type"] as? String == "tool_result" { tools.remove(b["tool_use_id"] as? String ?? "") }
            }
            wasCutOff = obj["isApiErrorMessage"] as? Bool == true
            if type == "user" {
                // Tool results are part of the turn; anything else starts a new one.
                if let blocks, !blocks.isEmpty, blocks.allSatisfy({ $0["type"] as? String == "tool_result" }) { return }
                state = .working
                tools = []
                wasCutOff = (blocks?.first?["text"] as? String ?? message["content"] as? String ?? "").hasPrefix("[Request interrupted by user")
                // (What was written before that is still what it said last.)
                if wasCutOff { return }
                replyID = nil
                replyText = []
                automatic = SessionTranscript.isAutomatic(obj)
                return
            }
            let id = message["id"] as? String ?? obj["uuid"] as? String ?? ""
            if id != replyID { replyID = id; replyText = [] }
            for block in blocks ?? [] where block["type"] as? String == "text" {
                if let t = block["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { replyText.append(t) }
            }
            if message["stop_reason"] as? String == "end_turn", !replyText.isEmpty {
                state = .finished(id: id, text: replyText.joined(separator: "\n\n"))
            } else {
                state = .working
            }
        }
    }

    /// A prompt that came from the session's own machinery, not from you.
    static func isAutomatic(_ obj: [String: Any]) -> Bool {
        if obj["isMeta"] as? Bool == true || obj["isCompactSummary"] as? Bool == true { return true }
        if let origin = obj["origin"] as? [String: Any], let kind = origin["kind"] as? String { return kind != "human" }
        // Older transcripts have no origin: go by the text's own markers.
        let message = obj["message"] as? [String: Any]
        let text = (message?["content"] as? String)
            ?? (message?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ") ?? ""
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)
        return ["<task-notification>", "<side-sessions-event>", "<ci-monitor-event>", "<<autonomous-loop", "Another Claude session sent"].contains { head.hasPrefix($0) }
    }

    /// Markdown as plain lines to speak: no symbols, links as their words,
    /// table rows with their column names, code blocks left out.
    public static func speakable(_ markdown: String) -> String {
        var out: [String] = []
        var inCode = false
        var table: [[String]] = []
        var tableHasHeader = false
        func endTable() {
            guard !table.isEmpty else { return }
            out += TableSpeech.lines(table, header: tableHasHeader).filter { !$0.isEmpty }
            table = []
            tableHasHeader = false
        }
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !inCode, line.hasPrefix("|") {
                // The rule under the column names (|---|---|).
                if line.range(of: #"^\|[\s:\-|]+$"#, options: .regularExpression) != nil { tableHasHeader = table.count == 1 }
                else { table.append(cells(ofRow: line).map(withoutMarks)) }
                continue
            }
            endTable()
            if line.hasPrefix("```") {
                if !inCode { out.append("(code block)") }
                inCode.toggle()
                continue
            }
            if inCode || line.isEmpty { continue }
            let plain = withoutMarks(line.replacingOccurrences(of: #"^(?:#{1,6}\s+|(?:[-*+]|\d+[.)])\s+|>\s?)"#, with: "", options: .regularExpression))
            if !plain.isEmpty { out.append(plain) }
        }
        endTable()
        return out.joined(separator: "\n")
    }

    /// A line without link addresses and emphasis marks.
    private static func withoutMarks(_ line: String) -> String {
        line.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(\*\*|__|\*|`|~~)"#, with: "", options: .regularExpression)
    }

    /// The cells of a Markdown table row, empty ones included ("\\|" is a bar in the text).
    private static func cells(ofRow line: String) -> [String] {
        var row = Substring(line.replacingOccurrences(of: "\\|", with: "\u{1}")).dropFirst()
        if row.last == "|" { row = row.dropLast() }
        return row.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces)
        }
    }

    /// A session title short enough to say: no emoji, at most `words` words.
    public static func shortName(_ raw: String, words: Int = 4) -> String {
        let title = raw.replacingOccurrences(of: "&", with: " and ")
        let plain = String(title.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "." || $0 == "'"
        }.map(Character.init))
        // Cut at a bracket or colon first: "Story Factory dashboard (v2)".
        let head = title.components(separatedBy: CharacterSet(charactersIn: "(:[")).first.map { part in
            String(part.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "." || $0 == "'" }.map(Character.init))
        } ?? plain
        let source = head.trimmingCharacters(in: .whitespaces).count >= 3 ? head : plain
        let parts = source.split(separator: " ").prefix(words)
        return parts.isEmpty ? "A session" : parts.joined(separator: " ")
    }
}
