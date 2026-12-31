import Foundation

/// Cuts a reply into sentences while it's still being written, so the first one can
/// be spoken at once.
public struct SentenceCutter: Sendable {
    private var text = ""
    private var first = true
    /// A long first sentence is cut at a comma once this much is there: the voice starts sooner.
    static let firstClause = 24, longFirst = 60
    private static let notEnds: Set<String> = ["mr", "mrs", "ms", "dr", "st", "vs", "e.g", "i.e", "eg", "ie", "no", "approx"]

    public init() {}

    /// More of the reply arrived: the sentences now complete.
    public mutating func add(_ more: String) -> [String] {
        text += more
        var out: [String] = []
        while let end = cut() {
            take(upTo: end, into: &out)
        }
        return out
    }

    /// The reply is over: what's left of it.
    public mutating func finish() -> [String] {
        var out: [String] = []
        take(upTo: text.endIndex, into: &out)
        first = true
        return out
    }

    private mutating func take(upTo end: String.Index, into out: inout [String]) {
        let piece = text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        text = String(text[end...])
        guard piece.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        first = false
        out.append(piece)
    }

    /// Where the first complete sentence ends: a mark followed by a space (so "3.5"
    /// and a mark the reply has only just reached don't count), or a line's end.
    private func cut() -> String.Index? {
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i], next = text.index(after: i)
            if c.isNewline { return next }
            if ".!?…।".contains(c) {
                var after = next
                while after < text.endIndex, "\"'”’)".contains(text[after]) { after = text.index(after: after) }
                if after < text.endIndex, text[after].isWhitespace, c != "." || !Self.isAbbreviation(text[..<i]) { return after }
            }
            i = next
        }
        guard first, text.count >= Self.longFirst else { return nil }
        let from = text.index(text.startIndex, offsetBy: Self.firstClause)
        guard let comma = text[from...].firstIndex(where: { ",;:—".contains($0) }) else { return nil }
        let after = text.index(after: comma)
        return after < text.endIndex && text[after].isWhitespace ? after : nil
    }

    private static func isAbbreviation(_ before: Substring) -> Bool {
        let word = before.reversed().prefix { !$0.isWhitespace && $0 != "(" }.reversed()
        // A numbered list ("1. First") or an initial isn't the end of a sentence either.
        return notEnds.contains(String(word).lowercased()) || (word.count <= 2 && word.allSatisfy(\.isNumber) && before.allSatisfy { $0.isNumber || $0.isWhitespace })
            || (word.count == 1 && word.allSatisfy { $0.isUppercase && $0 != "I" })
    }
}

/// What a spoken turn means to the conversation itself.
public enum SpokenTurn: Equatable, Sendable {
    /// Nothing to answer (silence, "mm").
    case nothing
    /// Only be quiet.
    case hush
    case hangUp
    /// The microphone off, the conversation kept.
    case micOff
    /// Stopped half-way ("and…"): more is probably coming.
    case unfinished
    case say

    private static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "hm", "hmm", "mm", "mmm", "mhm", "ah", "er", "erm", "huh"]
    private static let hushes: Set<String> = ["stop", "stop talking", "stop it", "be quiet", "quiet", "okay stop", "ok stop", "stop stop", "wait stop"]
    private static let hangUps: Set<String> = ["hang up", "end the call", "end call", "stop the call", "okay hang up", "ok hang up", "goodbye", "bye bye", "bye claude",
                                               "goodbye claude", "okay goodbye", "okay bye"]
    private static let micOffs: Set<String> = {
        var out: Set<String> = []
        for m in ["mic", "mike", "microphone"] {
            for the in ["the ", "my ", "your ", ""] { for v in ["turn off \(the)\(m)", "switch off \(the)\(m)", "turn \(the)\(m) off", "switch \(the)\(m) off", "mute \(the)\(m)", "\(the)\(m) off"] { out.insert(v) } }
        }
        return out
    }()
    /// “Cancel that”, but not “I think that”.
    private static let asks: Set<String> = ["cancel", "cancell", "stop", "do", "fix", "forget", "repeat", "explain", "what's", "what’s", "who's", "who’s"]
    private static let joins: Set<String> = ["and", "or", "but", "so", "because", "if", "that", "the", "a", "an", "to", "of", "for", "with", "in", "on", "at",
                                             "from", "like", "um", "uh", "my", "your", "when", "then", "which"]

    public init(_ text: String) {
        let words = text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }.map(String.init)
        let real = words.filter { !Self.fillers.contains($0) }
        guard real.contains(where: { $0.contains { $0.isLetter || $0.isNumber } }) else { self = .nothing; return }
        let all = real.joined(separator: " ")
        if Self.hushes.contains(all) { self = .hush }
        else if Self.hangUps.contains(all) { self = .hangUp }
        else if Self.micOffs.contains(real.filter { !["okay", "ok", "please", "now", "claude", "and"].contains($0) }.joined(separator: " ")) { self = .micOff }
        // (“Cancel that”, “what's that” are whole.)
        else if words.count > 1, Self.joins.contains(words.last ?? ""), !(words.count < 4 && words.last == "that" && Self.asks.contains(words[0])) { self = .unfinished }
        else { self = .say }
    }
}
