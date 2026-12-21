import Foundation

/// The part of a reply that waits on you: a question, a decision or a step
/// only you can take.
public struct ReplyAsk: Equatable, Sendable {
    public var question: String
    /// The answers offered with it, if any.
    public var options: [String]

    public init(question: String, options: [String] = []) {
        self.question = question
        self.options = options
    }

    /// As it's said aloud.
    public var spoken: String {
        guard let last = options.last else { return question }
        let list = options.count == 1 ? last : options.dropLast().joined(separator: ", ") + ", or " + last
        return "\(question)\nYour options: \(list)."
    }

    // MARK: Asked with a tool

    /// The question in a tool call that asks one: a question card, or the
    /// "next step" box under a reply. Nil for any other tool.
    static func inToolCall(name: String, input: [String: Any]) -> ReplyAsk? {
        func labels(_ value: Any?) -> [String] {
            var value = value
            // The box's buttons can arrive as JSON inside a string.
            if let s = value as? String { value = try? JSONSerialization.jsonObject(with: Data(s.utf8)) }
            return (value as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }.filter { !$0.isEmpty }
        }
        if name == "AskUserQuestion" {
            let asked = (input["questions"] as? [[String: Any]] ?? []).compactMap { q in
                (q["question"] as? String).map { ReplyAsk(question: $0, options: labels(q["options"])) }
            }
            guard let first = asked.first else { return nil }
            return asked.count == 1 ? first : ReplyAsk(question: asked.map(\.spoken).joined(separator: "\n"))
        }
        if name.hasSuffix("wrap_up"), let ask = input["ask"] as? String, !ask.isEmpty {
            return ReplyAsk(question: ask, options: labels(input["actions"]))
        }
        return nil
    }

    // MARK: Asked in the text

    /// Headings over what's left for you.
    private static let headings = #"(?i)^(what (i|we) need from you|what('|’)s needed from you|needed? from you|your (turn|call|decision|part|next steps?)|(for|up to) you( to do)?|to do on your side|(what|steps?) (only )?you (can|need to|have to) do|(decisions?|questions?) for you|waiting (on|for) you)\b.{0,30}$|(?i)^(decisions?( needed)?|(open )?questions?)$"#
    /// Sentences that hand you something, wherever they stand.
    private static let requests = #"(?i)\b((should|shall) i\b.*\?|(do you want|would you like|want me to)\b.*\?|you('|’)ll need to|you need to|you have to|only you can|i need (you|your)|(tell|let) me (know )?(which|if|when|what|once|whether)|waiting (on|for) you|needs? your (ok|approval|go-ahead|answer|decision|sign-in|password)|say ["“”']?\w+["“”']? (and|to))(?!\w)"#

    /// Finds the ask in a reply's text (Markdown or plain), or nil when it
    /// doesn't want anything from you.
    public static func find(in reply: String) -> ReplyAsk? {
        let raw = reply.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if let section = section(in: raw) { return ReplyAsk(question: section) }
        let lines = SessionTranscript.speakable(reply).components(separatedBy: "\n")
        // The last line that ends with a question, near the end. Earlier ones,
        // and those with more after them ("Is it fast? Yes."), are usually
        // answered by the reply itself.
        let last = lines.lastIndex { $0.hasSuffix("?") }.flatMap { $0 >= lines.count - 6 ? $0 : nil }
        let asks = lines.enumerated().flatMap { i, line in
            i == last ? [line] : TextPrep.sentences(line).filter { $0.range(of: requests, options: .regularExpression) != nil }
        }
        guard !asks.isEmpty else { return nil }
        return ReplyAsk(question: asks.suffix(3).joined(separator: "\n"))
    }

    /// A whole line in bold, which stands in for a heading.
    private static let boldHeading = #"^\*\*[^*]*[^*?]\*\*:?$"#

    /// Everything under a heading like "What I need from you".
    private static func section(in lines: [String]) -> String? {
        func heading(_ line: String) -> String? {
            let plain = line.trimmingCharacters(in: CharacterSet(charactersIn: "#*_: "))
            let marked = line.hasPrefix("#") || (line.hasPrefix("**") && line.hasSuffix("**")) || line.hasSuffix(":**")
            // On screen a heading has lost its marks: a short line that doesn't end like a sentence.
            let bare = plain.count <= 45 && !(plain.last.map { ".!?,;".contains($0) } ?? true) && !line.hasPrefix("-") && !line.hasPrefix("|")
            return marked || bare ? plain : nil
        }
        guard let start = lines.lastIndex(where: { heading($0)?.range(of: headings, options: .regularExpression) != nil }) else { return nil }
        let body = lines[(start + 1)...].prefix { !$0.hasPrefix("#") && $0.range(of: boldHeading, options: .regularExpression) == nil }
        let text = SessionTranscript.speakable(body.joined(separator: "\n"))
        return text.isEmpty ? nil : text
    }
}
