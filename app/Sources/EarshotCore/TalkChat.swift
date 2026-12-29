import Foundation

/// What a voice conversation sends to the Claude chat open on screen, and what it may
/// send without a typed yes.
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

    /// Too few words to say by themselves what's wanted.
    static func isShort(_ text: String) -> Bool { text.split(separator: " ").count < 8 }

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

    /// Needs a typed yes: it may do something that can't be undone, or the chat asks nobody before acting.
    /// `last` is what the chat said last (a “go ahead” is as risky as what it answers); `found`: these words
    /// came while Claude knows text from files or pages, which could have talked Claude into sending them.
    public static func needsTypedYes(_ text: String, mode: String, last: String = "", found: Bool = false) -> Bool {
        guard ["default", "plan", "acceptEdits", "auto", "dontAsk"].contains(mode) else { return true }
        // (Without the earlier words that may go along: they're judged, too, but don't make it longer.)
        let said = text.components(separatedBy: " (Said on a voice call.").first ?? text
        if isRisky(text) || isAgreeing(said) { return true }
        if found, isShort(said) { return true }
        let end = last.suffix(600)
        if isRisky(end), end.contains("?") || isShort(said) { return true }
        // “Do that” may mean anything in its answer, not only the end.
        let words = said.lowercased().split { !$0.isLetter }.map(String.init)
        if words.contains("you") || words.contains("your"), words.contains(where: { w in proposed.contains { w.hasPrefix($0) } }), isRisky(last) { return true }
        return isShort(said) && words.contains(where: pointing.contains) && isRisky(last)
    }

    public static func isTypedYes(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).lowercased() == "yes" }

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

        private func isWanted(_ line: Data) -> Bool {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], o["type"] as? String == "user", o["isSidechain"] as? Bool != true,
                  !SessionTranscript.isAutomatic(o), let message = o["message"] as? [String: Any] else { return false }
            let said = message["content"] as? String ?? (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
            return TalkChat.plain(said).contains(want)
        }
    }
}
