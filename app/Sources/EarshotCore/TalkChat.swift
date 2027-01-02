import Foundation

/// What a voice conversation sends to the Claude chat open on screen, and how sure
/// it must be before it does.
public enum TalkChat {
    /// The chat's own id at the end of its address (…/local_0123…).
    public static func id(inPath path: String) -> String? {
        guard let last = path.split(separator: "/").last.map(String.init), last.hasPrefix("local_"), UUID(uuidString: String(last.dropFirst(6))) != nil else { return nil }
        return last
    }

    /// The user's words, unchanged. A short one (“yes, fix that”) gets what they said just
    /// before with it. Never anything Claude said or a task found: this chat can change things.
    public static func message(_ words: String, before: [String]) -> String {
        // The box takes some first characters for commands.
        let said = String(plain(words).drop { "/!#@".contains($0) || $0 == " " })
        guard isShort(said) else { return said }
        let earlier = before.suffix(2).map { "“\(plain($0))”" }
        return earlier.isEmpty ? said : "\(said) (Said on a voice call. Just before that I said: \(earlier.joined(separator: ", then ")))"
    }

    /// Takes back words that are on their way: a no, a stop or a correction. Anything else said meanwhile
    /// (a question, a remark) isn't a reason not to send them. `asked`: the user is asked about them right now.
    public static func callsBack(_ text: String, asked: Bool = false) -> Bool {
        if TalkTask.isStop(text) || SpokenTurn(text) == .hush || TalkYes(text) == .no { return true }
        let w = text.lowercased().split { !($0.isLetter || $0 == "'" || $0 == "’") }.map { $0.replacingOccurrences(of: "’", with: "'") }, all = " " + w.joined(separator: " ") + " "
        if ["don't send", "do not send", "not send", "cancel", "stop", "instead", "i meant", "i mean", "hold on", "wait", "forget it", "never mind", "nevermind", "other one", "wrong"].contains(where: { all.contains(" \($0) ") }) { return true }
        if asked, ["another one", "later", "not now"].contains(where: { all.contains(" \($0) ") }) { return true }
        // “No, …” and “Actually, …” start a correction; “why not?” doesn't.
        return !text.contains("?") && (w.prefix(3).contains { ["no", "nope", "don't", "not", "actually", "sorry", "rather"].contains($0) })
    }

    /// Means words that were called back before: “okay, send it”, “try again”, “no, send that to Dusk”.
    public static func sendsAgain(_ text: String) -> Bool {
        guard !text.contains("?") else { return false }
        let all = " " + text.lowercased().split { !$0.isLetter }.joined(separator: " ") + " "
        return TalkYes(text, toSend: true) == .yes || [" try again ", " try it again ", " try that again "].contains(where: all.contains)
            || all.range(of: #" (send|pass) (it|that|this|them|those|the message|that message|this message) "#, options: .regularExpression) != nil
    }

    /// Nothing else is in it: no wishes of its own that would have to go along.
    public static func onlySendsAgain(_ text: String) -> Bool {
        let all = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        guard sendsAgain(text), !(" " + all + " ").contains(" and "), !(" " + all + " ").contains(" but ") else { return false }
        return TalkYes(text, toSend: true) == .yes || all.range(of: #"^((okay|ok|no|yes|yeah|now|then|just|please|actually|can you|i want you to|i want to|let s) )*((send|pass) (it|them|those|the message|(that|this)( message)?)|try( it| that)? again)( on| over| along)?( to( \S+){1,6})?( now| please| instead| after all)*$"#, options: .regularExpression) != nil
    }

    /// Says outright that something isn't to be sent, whenever that's said.
    public static func forbids(_ text: String) -> Bool {
        text.lowercased().replacingOccurrences(of: "’", with: "'").range(of: #"\b(don't|do not|not|never) (send|pass|tell)\b|\bcancel (that|it|the message)\b"#, options: .regularExpression) != nil
    }

    /// Too few words to say by themselves what's wanted.
    public static func isShort(_ text: String) -> Bool { text.split(separator: " ").count < 8 }

    private static let riskyStarts = ["delet", "remov", "eras", "wipe", "wiping", "discard", "destr", "truncat", "overwr", "overrid", "revert", "reset", "undo", "clean", "clear", "drop",
                                      "push", "forc", "merg", "deploy", "releas", "publish", "submit", "commit", "approv", "send", "sent", "email", "mail", "messag", "repl", "shar", "invit",
                                      "pay", "paid", "buy", "purchas", "transfer", "refund", "subscri", "unsubscri", "cancel", "install", "uninstall", "upgrad", "migrat", "databas", "setting",
                                      "permission", "password", "secret", "token", "credential", "kill", "shutdown", "restart", "reboot", "server", "archiv", "renam", "rollback", "production",
                                      "purg", "trash", "nuke", "disabl", "reformat", "charg", "forward", "rebas", "amend", "squash", "stash", "expos", "grant", "revok"]
    private static let riskyWords: Set<String> = ["post", "posts", "posting", "posted", "ship", "ships", "shipping", "shipped", "live", "prod", "order", "key", "keys", "move", "moves", "moving", "sudo", "rm", "empty", "wire", "donate", "tweet", "call"]
    private static let riskyPhrases = ["roll back", "rolling back", "roll it back", "get rid", "getting rid", "take down", "take it down", "tear down", "shut down", "shut it down", "throw away",
                                       "throw it away", "throw out", "turn off", "switch off", "log out", "sign out"]
    private static let agreeing: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "okay", "ok", "alright", "right", "fine", "good", "great", "cool", "perfect", "sounds", "go", "ahead", "for", "do", "it",
                                                "that", "this", "please", "thanks", "thank", "you", "continue", "proceed", "agreed", "correct", "exactly", "absolutely", "definitely", "then", "so", "and",
                                                "just", "now", "all", "first", "second", "option", "one", "two", "the", "is", "looks", "both", "let", "s", "lets", "us"]
    /// Words for something the chat proposed.
    private static let proposed = ["suggest", "propos", "describ", "mention", "recommend", "offer", "plan", "said", "ask"]
    /// Words that lean on what the chat said.
    private static let pointing: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "okay", "ok", "it", "that", "this", "those", "them", "these", "you", "your", "same", "ahead", "option", "one"]

    private static func isRisky(_ text: some StringProtocol) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        if words.contains(where: { w in riskyWords.contains(w) || riskyStarts.contains { w.hasPrefix($0) } }) { return true }
        let all = " " + words.joined(separator: " ") + " "
        return riskyPhrases.contains { all.contains(" \($0) ") }
    }

    /// Nothing but a yes, thanks or the like.
    public static func isAgreeing(_ text: String) -> Bool { text.lowercased().split { !$0.isLetter }.allSatisfy { agreeing.contains(String($0)) } }

    /// How sure Earshot must be that the user means it.
    public enum Check: Int, Comparable, Sendable {
        /// Goes at once (its name is said first, and any word stops it).
        case go
        /// Asked once more, aloud; a spoken yes is enough.
        case again
        /// The Return key: money, passwords, and deleting in bulk.
        case key
        public static func < (a: Check, b: Check) -> Bool { a.rawValue < b.rawValue }
    }

    private static let keyStarts = ["pay", "paid", "buy", "purchas", "refund", "donat", "subscri", "invoic", "money", "bank", "password", "passwd", "passcode", "credential", "secret", "wipe", "wiping", "eras", "nuke", "truncat", "permanent", "mkfs"]
    private static let keyPhrases = ["credit card", "debit card", "api key", "api keys", "access key", "private key", "access token", "force push", "push force", "push f", "for good", "delete everything", "delete all", "delete them all",
                                     "remove everything", "remove all", "drop database", "drop table", "drop schema", "drop the database", "drop the table", "delete the database", "delete the repo", "delete the repository", "repo delete", "reset hard", "rm rf", "rm fr", "rm r", "clean fd", "clean fdx",
                                     "transfer funds", "send dollars", "send rupees", "place the order", "place an order", "checkout and"]

    /// The same in commands, where the flags can be anywhere.
    private static let keyCommands = [#"\bgit\b[^|;&]*\bpush\b[^|;&]*(\s--force|\s-[a-z]*f\b|\s\+\S)"#, #"\brm\s[^|;&]*(-[a-z]*[rf]|--recursive|--force)"#, #"\bgit\b[^|;&]*\bclean\b[^|;&]*\s-"#, #"\breset\b[^|;&]*--hard"#,
                                      #"\bdelete\s+from\b"#, #"\bdrop\s+(table|database|schema)\b"#, #"\bfind\b[^|;&]*(-delete|-exec\s+rm)"#, #"\|\s*(sudo\s+)?\S*\b(ba|z)?sh\b"#, #"\b(stripe|razorpay|paypal)\b"#,
                                      #"\b(drop|delete|remove|wipe|reset)\b.{0,25}\b(database|repository|bucket|account)\b"#, #"\bdd\s+if="#, #"\b(terraform|pulumi)\s+destroy\b"#, #"\bkubectl\s+delete\b"#, #"\bgh\s+repo\s+delete\b"#, #"\bvolume\s+rm\b|\bprune\b"#, #"(ba|z)?sh\s+(-c\s+)?[<"']*\$?\(\s*curl"#]

    /// By its words alone.
    public static func level(_ text: some StringProtocol) -> Check {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init), all = " " + words.joined(separator: " ") + " "
        if words.contains(where: { w in keyStarts.contains { w.hasPrefix($0) } }) || keyPhrases.contains(where: { all.contains(" \($0) ") }) { return .key }
        let line = text.lowercased()
        if keyCommands.contains(where: { line.range(of: $0, options: .regularExpression) != nil }) { return .key }
        return isRisky(text) ? .again : .go
    }

    /// The modes in which a chat asks, or is checked, before it does anything harmful.
    public static let asksFirst: Set<String> = ["default", "plan", "acceptEdits", "auto", "dontAsk"]

    /// For the user's words on their way to a chat.
    /// `last` is what the chat said last (a “go ahead” is as risky as what it answers); `found`: these words
    /// came while Claude knows text from files or pages, which could have talked Claude into sending them.
    public static func check(_ text: String, mode: String, last: String = "", found: Bool = false) -> Check {
        // (Without the earlier words that may go along: they're judged, too, but don't make it longer.)
        let said = text.components(separatedBy: " (Said on a voice call.").first ?? text
        var out = level(text)
        // It asks nobody before acting, or that's unknown.
        if !asksFirst.contains(mode) { out = max(out, .again) }
        if isAgreeing(said) { out = max(out, last.isEmpty ? .again : level(last.suffix(600))) }
        if found, isShort(said) { out = max(out, .again) }
        let end = last.suffix(600)
        if isShort(said) { if isRisky(end) || level(end) == .key { out = max(out, level(end)) } }
        // A long one may still be a yes to it.
        else if end.contains("?"), level(end) != .go { out = max(out, agreeing.contains(said.lowercased().split { !$0.isLetter }.first.map(String.init) ?? "") ? level(end) : .again) }
        // “Do that” may mean anything in its answer, not only the end.
        let words = said.lowercased().split { !$0.isLetter }.map(String.init)
        if words.contains("you") || words.contains("your"), words.contains(where: { w in proposed.contains { w.hasPrefix($0) } }) { out = max(out, level(last)) }
        if isShort(said), words.contains(where: pointing.contains) { out = max(out, level(last)) }
        return out
    }

    /// On one line, with ordinary spaces: how two texts are compared, too.
    public static func plain(_ text: String) -> String {
        text.filter { !"\u{200B}\u{FEFF}".contains($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static let sendNames: Set<String> = ["send", "send message", "send prompt", "submit"]
    public static func isSend(_ label: String) -> Bool { sendNames.contains(plain(label).lowercased()) }

    /// Reads what's added to a chat's transcript until Claude has answered `text`.
    public struct Answer: Sendable {
        /// The words are in the chat.
        public private(set) var arrived = false
        /// Claude's finished answer to them.
        public private(set) var reply: String?
        private let want: String
        private var rest = Data(), reader = SessionTranscript.Reader(), over = false

        public init(to text: String) { want = TalkChat.plain(text) }

        public mutating func add(_ data: Data) {
            guard !data.isEmpty else { return }
            rest += data
            // The last line may still be being written.
            guard let end = rest.lastIndex(of: 0x0A) else { return }
            let lines = rest[..<end].split(separator: 0x0A)
            rest = Data(rest[(end + 1)...])
            for line in lines where !over {
                if !arrived {
                    guard isWanted(line) else { continue }
                    arrived = true
                }
                reader.add(line: Data(line))
                if case .finished(_, let text) = reader.state { reply = text } else if reply != nil { over = true }
            }
        }

        /// There won't be one: it was stopped.
        public func isStopped(at now: Date = Date()) -> Bool { arrived && reply == nil && reader.isStopped(at: now) }

        private func isWanted(_ line: Data) -> Bool {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], o["type"] as? String == "user", o["isSidechain"] as? Bool != true,
                  !SessionTranscript.isAutomatic(o), let message = o["message"] as? [String: Any] else { return false }
            let said = message["content"] as? String ?? (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
            return TalkChat.plain(said).contains(want)
        }
    }
}
