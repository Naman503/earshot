import Foundation

/// Pieces of "summarize this Claude reply" that need no app: finding the whole
/// reply a tapped paragraph belongs to, the instructions for the model, and
/// the check that a summary says nothing the reply didn't.
public enum ReplySummary {
    /// Replies shorter than this are read in full; a summary wouldn't save time.
    public static let minChars = 1200

    public struct Reply: Equatable, Sendable {
        public let id: String
        public let text: String
        public init(id: String, text: String) { self.id = id; self.text = text }
    }

    /// Every Claude message with text in a transcript piece: the final reply
    /// of each turn and the notes written between tool calls (the window shows
    /// both). One message's blocks are spread over several lines with one id.
    public static func replies(inTail tail: String, partial: Bool = false) -> [Reply] {
        var out: [Reply] = []
        var seen = Set<String>()
        var currentID: String?
        var current: [String] = []
        func flush() {
            if let id = currentID, !current.isEmpty, seen.insert(id).inserted {
                out.append(Reply(id: id, text: current.joined(separator: "\n\n")))
            }
        }
        var lines = tail.split(separator: "\n", omittingEmptySubsequences: true)
        if partial, !lines.isEmpty { lines.removeFirst() }
        for line in lines {
            guard line.contains("\"assistant\""), line.contains("\"text\""), let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
                  let message = obj["message"] as? [String: Any] else { continue }
            let id = message["id"] as? String ?? obj["uuid"] as? String ?? ""
            if id != currentID { flush(); currentID = id; current = [] }
            for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "text" {
                if let t = block["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { current.append(t) }
            }
        }
        flush()
        return out
    }

    /// A run of plain words from the tapped text that is written the same way
    /// in the transcript's JSON (no quotes, dashes or other escaped marks), to
    /// find an older reply deep in a big file without parsing all of it.
    public static func searchKey(_ snippet: String) -> String? {
        let runs = snippet.components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: " ")).inverted)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 18 }
        guard let best = runs.max(by: { $0.count < $1.count }) else { return nil }
        return String(best.prefix(60))
    }

    /// Letters and digits only, lowercased: markdown, spacing and quotes differ
    /// between the transcript and what the window shows.
    public static func normalized(_ s: String) -> String {
        String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// The reply (newest first) that contains the tapped text.
    public static func reply(containing snippet: String, in replies: [Reply]) -> Reply? {
        let key = normalized(snippet)
        guard key.count >= 24 else { return nil }
        // Match on a stretch from the middle of the paragraph: its ends can be
        // cut differently on screen.
        let start = key.index(key.startIndex, offsetBy: min(8, key.count / 6))
        let probe = String(key[start...].prefix(80))
        return replies.reversed().first { normalized($0.text).contains(probe) }
    }

    public static let instructions = """
        You summarize a reply from an AI coding assistant so its reader can listen to it instead of reading it. \
        Write plain spoken sentences: no lists, no markdown, no headings, no preamble such as "Here is a summary". \
        Speak to the reader as "you" and call the assistant "Claude". Start with the outcome: what was done or found. \
        Always keep: what changed, anything not done, not tested or uncertain, and every question or decision the reply asks of the reader (if it asks nothing, say nothing about that). \
        Keep names, version numbers, file names, numbers and amounts exactly as written; leave out commit hashes, paths and code. \
        Never add anything the reply doesn't say. Use 2 to 6 sentences; fewer for a short reply.
        """

    /// Things in `summary` that look like facts (numbers, versions, file names,
    /// hashes) but don't appear in `source`. Empty means it checks out.
    public static func unsupportedFacts(in summary: String, source: String) -> [String] {
        let src = source.lowercased()
        let srcDigits = normalized(source)
        var missing: [String] = []
        let patterns = [
            #"\b[0-9a-f]{7,40}\b"#,                     // hashes
            #"\b[\w-]+\.(?:swift|ts|tsx|js|mjs|json|md|py|sh|yml|yaml|plist|html|css|kt)\b"#, // file names
            #"\d+(?:[.,:]\d+)*"#,                        // numbers, versions, times
        ]
        var seen = Set<String>()
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { continue }
            let ns = summary as NSString
            for m in re.matches(in: summary, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: m.range)
                guard seen.insert(token.lowercased()).inserted else { continue }
                // A hash-like run of letters only is just a word ("added", "faced").
                if p.hasPrefix(#"\b[0-9a-f]"#), token.allSatisfy({ $0.isLetter }) { continue }
                let lower = token.lowercased()
                if token.first?.isNumber == true {
                    // Whole numbers only: "15" mustn't pass because the reply says "150".
                    let bounded = "(?<![\\d.,])" + NSRegularExpression.escapedPattern(for: lower) + "(?![\\d]|[.,]\\d)"
                    if src.range(of: bounded, options: .regularExpression) != nil { continue }
                    // "1,200" written as "1200".
                    let digits = normalized(token)
                    if token.contains(","), srcDigits.contains(digits) { continue }
                } else if src.contains(lower) { continue }
                // Small counts the model may derive ("two", "3 items"): allow 1–10.
                if let n = Int(token), (0...10).contains(n) { continue }
                missing.append(token)
            }
        }
        return missing
    }
}
