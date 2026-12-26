import Foundation
import NaturalLanguage

/// Turns raw on-screen text into short, speakable chunks.
public enum TextPrep {
    public struct Options: Equatable, Sendable {
        public var skipURLs = true
        public var skipCitations = true
        public var skipEmoji = true
        /// Say IDs, hashes, addresses, keys and long numbers briefly.
        public var shortenIDs = true
        /// In ordinary sentences, say a long file path as just its file name.
        public var shortenPaths = true
        public init() {}
    }

    /// Removes things that sound bad read aloud and normalizes whitespace,
    /// keeping paragraph breaks.
    /// Claude Code's plugin notes ("session-board its classic.Stop hook was
    /// skipped. "cc-plugin-sec-default" runs first and sent the event on past
    /// it.") show up under almost every reply; they're never worth hearing.
    /// The plugin name can be glued on, on its own line, or the note wrapped.
    public static func dropHookNotes(_ text: String) -> String {
        guard text.contains("hook was skipped") else { return text }
        let mark = "\u{1}"
        // Only the note itself: "its classic.Stop hook was skipped." plus its
        // "“x” runs first and sent the event on past it." sentence, if there.
        var s = text.replacingOccurrences(
            of: #"its classic\.\w+ hook was skipped\.(?:\s*["“”][^"“”\n]{1,60}["“”]\s+runs first(?:\s+\S+){0,12}?\s+past\s+it\.?)?"#,
            with: mark, options: .regularExpression)
        // Other wordings: just the sentence that says it, never its paragraph.
        s = s.replacingOccurrences(of: #"[^.!?\n\x{01}\s][^.!?\n\x{01}]*\bhook was skipped\b[^.!?\n]*[.!?]?(?:\s*["“”][^"“”\n]{1,60}["“”]\s+runs first[^.\n]*\.?)?"#,
                                   with: mark, options: .regularExpression)
        // The plugin name before it: glued on ("session-boardits"), a
        // hyphenated name before it, or alone on the line above.
        s = s.replacingOccurrences(of: #"(?:(?<=^|\n)[\w.@/-]{2,50}[ \t]*\n[ \t]*|(?<![\w.@/-])[\w.@/-]*-[\w.@/-]*[ \t]+|(?<![\w@/-])[\w@/-]{2,50})\x{01}"#,
                                   with: mark, options: .regularExpression)
        s = s.replacingOccurrences(of: #"[ \t]*\x{01}[ \t]*"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?m)^ +| +$"#, with: "", options: .regularExpression)
        return s
    }

    public static func clean(_ text: String, options: Options = Options()) -> String {
        // Web pages mark embedded objects (links, images, buttons) with U+FFFC;
        // treat them as breaks so menus don't run into the article.
        var s = text.replacingOccurrences(of: "\u{FFFC}", with: "\n")
        // Screen-reader labels chat apps put before each message.
        s = dropCompactPrompts(s)
        s = dropChatLabels(s)
        s = dropHookNotes(s)
        // Hidden keyboard hints chat apps give screen readers.
        s = s.replacingOccurrences(of: #"(?m)^\s*Use the up and down arrow keys to move between messages\.?\s*$"#, with: "", options: .regularExpression)
        s = speakableSymbols(s)
        if options.shortenIDs { s = shortenIDs(s) }
        if options.skipURLs {
            s = s.replacingOccurrences(of: #"https?://\S+|www\.\S+"#, with: " ", options: .regularExpression)
        }
        if options.shortenPaths { s = shortenPaths(s) }
        if options.skipCitations {
            // [1], [12], [3, 4], [citation needed]
            s = s.replacingOccurrences(of: #"\[(\d+(,\s*\d+)*|citation needed|edit)\]"#, with: "", options: .regularExpression)
        }
        if options.skipEmoji {
            s = String(String.UnicodeScalarView(s.unicodeScalars.filter {
                !($0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C))
            }))
        }
        let paragraphs = s.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"[ \t\x{00A0}]+"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #" +([.,;:!?])"#, with: "$1", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return paragraphs.joined(separator: "\n")
    }

    /// The "/compact …" message typed to shorten a Claude session: an
    /// instruction to Claude, never worth hearing when a reading runs on past
    /// the reply above it. Goes: the message after its "You said:" label, a
    /// line that is only "/compact", and the user's usual instructions wherever
    /// they show (each sentence on its own, as a reading can start at either).
    /// A sentence that merely mentions /compact stays.
    static func dropCompactPrompts(_ text: String) -> String {
        var s = text
        if s.contains("/compact") {
            func flat(_ line: String) -> String { line.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            var typed = ""  // the labelled message, while its own lines follow
            s = s.components(separatedBy: "\n").filter { line in
                let t = flat(line)
                if let r = t.range(of: #"^You (said|wrote): /compact\b"#, options: .regularExpression) {
                    typed = "/compact" + t[r.upperBound...]
                    return false
                }
                if t.isEmpty || t == "/compact" { return t.isEmpty }
                if !typed.isEmpty, typed.contains(t) || t.hasPrefix(typed) { return false }
                typed = ""
                return true
            }.joined(separator: "\n")
        }
        for sentence in compactSentences {
            s = s.replacingOccurrences(of: sentence, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s
    }

    private static let compactSentences: [String] = [
        #"['"‘“]?(?:/compact\s+)?Keep,\s+in\s+full:\s+what\s+the\s+user\s+asked\s+for\s+and\s+still\s+wants,[^.]{0,500}?errors\s+already\s+solved\.[ \t]*"#,
        #"Drop\s+raw\s+tool\s+output,\s+file\s+contents\s+that\s+can\s+be\s+read\s+again,\s+and\s+dead\s+ends\s+beyond\s+one\s+line\s+each\.?['"’”]?"#,
    ]

    /// Chat apps put a hidden heading before each message, "Claude responded:
    /// <its first sentence>". When the message itself follows, the heading only
    /// repeats it (the first sentence was read twice): drop it. Otherwise keep
    /// its text without the label.
    static func dropChatLabels(_ text: String) -> String {
        let label = #"^\s*(Claude|ChatGPT|Gemini|Copilot|You) (responded|said|wrote):\s*"#
        var lines = text.components(separatedBy: "\n")
        for i in lines.indices {
            guard let r = lines[i].range(of: label, options: .regularExpression) else { continue }
            let rest = String(lines[i][r.upperBound...])
            let next = lines[(i + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? ""
            let probe = String(rest.prefix(30))
            lines[i] = !probe.isEmpty && (next.hasPrefix(probe) || rest.hasPrefix(String(next.prefix(30))) && !next.isEmpty) ? "" : rest
        }
        return lines.joined(separator: "\n")
    }

    /// "/Users/me/project/Sources/App/Reader.swift" → "Reader.swift": a path
    /// with three or more parts, in the middle of a sentence. Dates (12/05/2026),
    /// "and/or" and web addresses are left alone.
    public static func shortenPaths(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<![\w:/.])(?:~|\.{1,2})?(?:/[\w.@+-]+){2,}/([\w.@+-]+)"#, with: "$1", options: .regularExpression)
    }

    /// Things that are there to be copied, not heard, said briefly: issue
    /// refs, commit hashes, IP addresses, UUIDs, keys, long numbers, and
    /// CONSTANT_NAMES as plain words.
    public static func shortenIDs(_ text: String) -> String {
        var s = text
        func sub(_ pattern: String, _ template: String, _ opts: NSString.CompareOptions = .regularExpression) {
            s = s.replacingOccurrences(of: pattern, with: template, options: opts)
        }
        // owner/repo#123 → number 123
        sub(#"\b[\w.-]+/[\w.-]+#(\d+)\b"#, "number $1")
        // commit 3447372 / sha 1a2b3c4d… → commit
        sub(#"(?i)\b(commit|hash|sha|revision)\s+[0-9a-f]{7,40}\b"#, "$1")
        // UUIDs
        sub(#"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#, "an ID")
        // IP addresses (with an optional port)
        sub(#"\b127\.0\.0\.1(:\d+)?\b|\blocalhost:\d+\b"#, "a local address")
        sub(#"\b\d{1,3}(\.\d{1,3}){3}(:\d+)?\b"#, "an IP address")
        // Keys and tokens: long runs mixing letters and digits, no spaces
        s = replaceMatches(in: s, pattern: #"\b[A-Za-z0-9_\-]{24,}\b"#) { m in
            m.rangeOfCharacter(from: .decimalDigits) != nil && m.rangeOfCharacter(from: .letters) != nil ? "a key" : m
        }
        // Standalone hex hashes (12+ chars with letters and digits)
        s = replaceMatches(in: s, pattern: #"\b[0-9a-f]{12,40}\b"#) { m in
            m.rangeOfCharacter(from: .decimalDigits) != nil && m.rangeOfCharacter(from: .letters) != nil ? "" : m
        }
        // Long numbers (8+ digits, not grouped with commas)
        sub(#"(?<![\d,.])\d{8,}(?![\d,.])"#, "a long number")
        // CONSTANT_NAMES → words: CI_BILLING_TOKEN → CI billing token
        s = replaceMatches(in: s, pattern: #"\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b"#) { m in
            m.split(separator: "_").map { $0.count > 3 ? $0.lowercased() : String($0) }.joined(separator: " ")
        }
        return s.replacingOccurrences(of: #"  +"#, with: " ", options: .regularExpression)
    }

    private static func replaceMatches(in s: String, pattern: String, _ transform: (String) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += transform(ns.substring(with: m.range))
            last = NSMaxRange(m.range)
        }
        return out + ns.substring(from: last)
    }

    /// Key and arrow symbols the voice would say wrongly or not at all.
    public static func speakableSymbols(_ text: String) -> String {
        var s = text
        for (symbol, word) in [("⌃", "Control "), ("⌥", "Option "), ("⌘", "Command "), ("⇧", "Shift "), ("⎋", "Escape "),
                               ("⏎", "Return "), ("↩", "Return "), ("⌫", "Delete "), ("⇥", "Tab ")] {
            s = s.replacingOccurrences(of: symbol, with: word)
        }
        // "Settings → Reading" reads as "Settings, then Reading"; "A → B" in prose as "A to B".
        s = s.replacingOccurrences(of: #"\s*(→|⇒|➜|⟶|->)\s*"#, with: " to ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s*(←|⇐|<-)\s*"#, with: " from ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(\d)\s*×\s*(\d)"#, with: "$1 by $2", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(\d(?:\.\d+)?)×"#, with: "$1 times", options: .regularExpression)
        s = s.replacingOccurrences(of: "…", with: "...")
        // Bullets, box drawing and similar marks are read as nothing but can trip the voice.
        s = s.replacingOccurrences(of: #"[•·▪▸►◦‣⁃■□▶︎✓✔✗✘☐☑︎│┃─━┌┐└┘├┤]"#, with: " ", options: .regularExpression)
        return s
    }

    /// Splits text into sentence-sized chunks for streaming synthesis. Long
    /// sentences are broken at punctuation so the first audio starts quickly.
    public static func chunks(_ text: String, maxLength: Int = 220, firstMaxLength: Int = 60) -> [String] {
        var out: [String] = []
        for paragraph in text.components(separatedBy: "\n") {
            for sentence in sentences(paragraph) {
                if out.isEmpty, sentence.count > firstMaxLength, let head = firstPiece(of: sentence, limit: firstMaxLength) {
                    // Only the very first piece is short (it starts the
                    // reading); the rest of its sentence goes in one piece,
                    // so there's just one join.
                    out.append(head)
                    let rest = sentence.dropFirst(head.count).drop(while: { $0 == " " })
                    if !rest.isEmpty { out.append(contentsOf: split(String(rest), limit: maxLength)) }
                } else {
                    out.append(contentsOf: split(sentence, limit: out.isEmpty ? firstMaxLength : maxLength))
                }
            }
        }
        return out
    }

    /// The sentences of one paragraph, trimmed.
    static func sentences(_ paragraph: String) -> [String] {
        guard !paragraph.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = paragraph
        return tokenizer.tokens(for: paragraph.startIndex..<paragraph.endIndex)
            .map { paragraph[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The opening words of a sentence, at most `limit` long, cut where a
    /// voice would naturally pause: at a comma or similar if there is one,
    /// else between words but never right after "the", "to", "of"… (a pause
    /// there sounds broken).
    static func firstPiece(of sentence: String, limit: Int) -> String? {
        let window = sentence.prefix(limit)
        let minCut = window.index(window.startIndex, offsetBy: limit / 3)
        if let p = window[minCut...].lastIndex(where: { ",;:—–)".contains($0) }) {
            return String(sentence[...p]).trimmingCharacters(in: .whitespaces)
        }
        let glue: Set<String> = ["the", "a", "an", "to", "of", "in", "on", "for", "and", "or", "so", "with", "at", "by",
                                 "from", "is", "are", "was", "were", "be", "that", "this", "these", "my", "your", "its",
                                 "our", "their", "his", "her", "as", "if", "but", "not", "no", "it", "i", "you", "we",
                                 "they", "he", "she", "can", "will", "would", "should", "has", "have", "had", "do", "does"]
        var cut = window.endIndex
        while let space = window[minCut..<cut].lastIndex(of: " ") {
            let before = window[..<space].split(separator: " ").last.map { $0.lowercased() } ?? ""
            if !glue.contains(before.trimmingCharacters(in: .punctuationCharacters)) {
                return String(sentence[..<space])
            }
            cut = space
        }
        return nil  // no good place: keep the sentence whole
    }

    /// Breaks one sentence into pieces no longer than `limit`, preferring
    /// clause punctuation, then spaces.
    static func split(_ sentence: String, limit: Int) -> [String] {
        guard sentence.count > limit else { return [sentence] }
        var pieces: [String] = []
        var rest = Substring(sentence)
        while rest.count > limit {
            let window = rest.prefix(limit)
            let minCut = window.index(window.startIndex, offsetBy: limit / 3)
            let cut = window[minCut...].lastIndex(where: { ",;:—–)".contains($0) }).map { rest.index(after: $0) }
                ?? window[minCut...].lastIndex(of: " ")
                ?? window.endIndex
            pieces.append(rest[..<cut].trimmingCharacters(in: .whitespaces))
            rest = rest[cut...].drop(while: { $0 == " " })
        }
        if !rest.isEmpty { pieces.append(String(rest)) }
        return pieces.filter { !$0.isEmpty }
    }
}

extension TextPrep {
    /// Drops site chrome (menus, links, buttons) above the first real paragraph,
    /// keeping up to two short lines right before it (a headline, a byline).
    public static func mainContent(_ text: String, minParagraph: Int = 100) -> String {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).count >= minParagraph }) else { return text }
        var start = first
        while start > 0, first - start < 2 {
            let prev = lines[start - 1].trimmingCharacters(in: .whitespaces)
            guard prev.count >= 12, prev.count < minParagraph else { break }
            start -= 1
        }
        return lines[start...].joined(separator: "\n")
    }

    /// Strips the "Here is a summary of the page:" style openers models add.
    public static func dropPreamble(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*(here(’|')?s|here is|this is)\s+(a|the|your)\s+(short\s+|brief\s+|quick\s+)?summary[^:\n]*:\s*"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits text at paragraph breaks into sections of at most `size` characters.
    public static func sections(_ text: String, size: Int) -> [String] {
        var out: [String] = []
        var current = ""
        for para in text.components(separatedBy: "\n") where !para.isEmpty {
            for piece in para.count > size ? split(para, limit: size) : [para] {
                if current.count + piece.count + 1 > size, !current.isEmpty {
                    out.append(current)
                    current = ""
                }
                current += current.isEmpty ? piece : "\n" + piece
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

extension TextUnits {
    /// Widens a paragraph with the `before` paragraphs above it and `after`
    /// below it (`after` < 0 means to the end). Only real paragraphs (≥ `minLength`
    /// characters) count; headings and short lines between them come along.
    public static func expand(current: String, before: String, after: String,
                              paragraphsBefore: Int, paragraphsAfter: Int, minLength: Int = 30) -> String {
        func lines(_ s: String) -> [String] {
            s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var head: [String] = []
        if paragraphsBefore > 0 {
            var count = 0
            for line in lines(before).reversed() {
                head.insert(line, at: 0)
                if line.count >= minLength { count += 1 }
                if count == paragraphsBefore { break }
            }
        }
        var tail: [String] = []
        if paragraphsAfter != 0 {
            var count = 0
            for line in lines(after) {
                if paragraphsAfter > 0, count == paragraphsAfter, line.count >= minLength { break }
                tail.append(line)
                if line.count >= minLength { count += 1 }
            }
            // Don't end on a dangling heading.
            while paragraphsAfter > 0, let last = tail.last, last.count < minLength { tail.removeLast() }
        }
        return (head + [current.trimmingCharacters(in: .whitespacesAndNewlines)] + tail).joined(separator: "\n")
    }
}

/// A word the voice gets wrong and how to say it instead.
public struct Pronunciation: Codable, Hashable, Sendable, Identifiable {
    public var word: String
    public var say: String
    public var id: String { word }
    public init(word: String, say: String) { self.word = word; self.say = say }
}

extension TextPrep {
    /// Replaces whole words (case-insensitive) with how they should be said.
    public static func apply(_ fixes: [Pronunciation], to text: String) -> String {
        fixes.reduce(text) { s, fix in
            let word = fix.word.trimmingCharacters(in: .whitespaces)
            guard !word.isEmpty else { return s }
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{L}\\p{N}])"
            return s.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: fix.say),
                                          options: [.regularExpression, .caseInsensitive])
        }
    }

    /// Chunks plus the paragraph each one starts in (for skipping by paragraph).
    public static func chunksWithParagraphs(_ text: String) -> [(text: String, paragraph: Int)] {
        pieces(text, technical: .read).map { ($0.text, $0.paragraph) }
    }

    /// What to do with code, commands, file paths and tool-call lines.
    public enum TechnicalText: String, CaseIterable, Codable, Sendable {
        case fast, skip, silent, read

        public var title: String {
            switch self {
            case .fast: "Read them very fast, with long paths shortened"
            case .skip: "Skip them (just say “code”)"
            case .silent: "Skip them silently"
            case .read: "Read them like everything else"
            }
        }
    }

    /// One piece to speak: its text, the paragraph it starts in, and whether
    /// it's technical (to be read at the fast speed).
    public struct Piece: Equatable, Sendable {
        public var text: String
        public var paragraph: Int
        public var technical: Bool
    }

    /// Chunks with code and commands handled as asked. Consecutive technical
    /// lines become one block; when skipped, the block is just "Code."
    /// `firstMax`: the longest the reading's first piece may be (shorter
    /// starts sooner; a fast voice can afford a shorter one).
    public static func pieces(_ text: String, technical mode: TechnicalText, firstMax: Int = 60) -> [Piece] {
        var out: [Piece] = []
        var lastWasSkippedCode = false
        var lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        // A mod notice is a name line ("session-board") then "reloaded (8 hooks: …)".
        for i in lines.indices.reversed() where i > 0 && lines[i].range(of: #"^reloaded \(\d+ hooks?\b"#, options: .regularExpression) != nil
            && !lines[i - 1].trimmingCharacters(in: .whitespaces).contains(" ") {
            lines[i - 1] = ""
        }
        for (i, line) in lines.filter({ !$0.isEmpty && !isChangeSummary($0) }).enumerated() {
            guard mode != .read, isTechnical(line) else {
                // A short first piece makes reading start sooner (~0.3 s less).
                out += chunks(line, firstMaxLength: out.isEmpty ? firstMax : 220).map { Piece(text: $0, paragraph: i, technical: false) }
                lastWasSkippedCode = false
                continue
            }
            if mode == .silent { continue }
            if mode == .skip {
                if !lastWasSkippedCode { out.append(Piece(text: "Code.", paragraph: i, technical: false)) }
                lastWasSkippedCode = true
                continue
            }
            let spoken = speakableCode(line)
            guard spoken.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
            out += split(spoken, limit: 220).map { Piece(text: $0, paragraph: i, technical: true) }
        }
        return out
    }

    /// The file-change card under an agent's reply ("Changed 3 files",
    /// "ci-runner.py 145 additions, 212 deletions", "See all") and mod notices
    /// ("session-board reloaded (8 hooks: …)").
    public static func isChangeSummary(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.range(of: #"^(Changed|Created|Edited|Deleted) \d+ files?$|\d+ additions?, \d+ deletions?$|\d+ added, \d+ removed$|^See all\b|^reloaded \(\d+ hooks?\b"#,
                       options: .regularExpression) != nil
    }

    private static let commands: Set<String> = [
        "git", "npm", "npx", "yarn", "pnpm", "bun", "cd", "ls", "cat", "grep", "rg", "sed", "awk", "find", "curl", "wget",
        "sudo", "brew", "pip", "pip3", "python", "python3", "node", "deno", "swift", "xcodebuild", "xcrun", "docker",
        "kubectl", "ssh", "scp", "rsync", "rm", "mv", "cp", "mkdir", "touch", "chmod", "chown", "echo", "export", "make",
        "cargo", "go", "uv", "gh", "defaults", "pkill", "killall", "ps", "tail", "head", "launchctl", "codesign", "ditto",
        "osascript", "sh", "bash", "zsh", "source", "tar", "unzip", "jq", "wc", "sort", "diff", "systemctl", "journalctl",
        "gradle", "gradlew", "./gradlew", "adb", "flutter", "pod", "vim", "nano", "tmux", "kill", "lsof", "env", "which",
    ]

    /// Claude / agent tool rows: "Ran 3 commands", "Read TextPrep.swift", "Edited AppDelegate.swift".
    private static let toolVerbs: Set<String> = [
        "ran", "running", "read", "reading", "edited", "editing", "wrote", "writing", "searched", "searching",
        "listed", "created", "updated", "fetched", "called", "viewed", "opened", "explored", "grepped", "globbed",
    ]

    /// True for lines of code, shell commands, file paths, logs and tool rows:
    /// text that's there to look at, not to listen to.
    public static func isTechnical(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2 else { return false }
        if t.hasPrefix("$ ") || t.hasPrefix("% ") || t.hasPrefix(">>> ") || t.hasPrefix("#!") { return true }
        let words = t.split(separator: " ").map(String.init)
        let first = words.first?.lowercased() ?? ""
        let endsLikeProse = t.last.map { ".!?:”\"".contains($0) } ?? false
        // Shell commands: a known program, then flags, paths or arguments.
        if commands.contains(first), words.count >= 2, !endsLikeProse || t.contains(" -") || t.contains("/") { return true }
        // Tool-call rows, which are short and never end like a sentence.
        if toolVerbs.contains(first), !endsLikeProse, t.count < 140,
           t.range(of: #"\b(commands?|files?|lines?|results?)\b|[\w-]+\.\w{1,6}\b|/"#, options: .regularExpression) != nil { return true }
        // Mostly symbols: code, JSON, regexes, logs.
        let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        let symbols = t.unicodeScalars.filter { "{}[]()<>=;$|\\`_*#@&~^/:\"'".unicodeScalars.contains($0) }.count
        if t.count > 6, Double(symbols) > Double(max(letters, 1)) * 0.22 { return true }
        // Code shapes: calls, assignments, declarations, arrows.
        if t.range(of: #"^(let|var|const|func|def|class|struct|enum|import|return|if|for|while|public|private|static|async|await|fn|val|guard|case|switch)\b.*[({=:;]"#,
                   options: .regularExpression) != nil { return true }
        if t.range(of: #"[\w\])]\.[a-zA-Z_]\w*\(|\w+\(.*\)\s*[;{]?$|\s=>\s|->\s|\s:=\s|==|!=|&&|\|\|"#, options: .regularExpression) != nil,
           words.count <= 14, !endsLikeProse { return true }
        // A bare path or file name on its own line.
        if words.count <= 2, t.range(of: #"^[~./\w-]*/[\w./-]+$|^[\w-]+\.(swift|py|js|ts|tsx|json|md|sh|yml|yaml|toml|kt|java|go|rs|c|h|m|plist|txt|log|html|css)$"#,
                                     options: .regularExpression) != nil { return true }
        return false
    }

    /// Technical text made quick to hear: paths shortened to the file name,
    /// symbols and punctuation runs dropped, identifiers split into words.
    public static func speakableCode(_ line: String) -> String {
        var s = line
        // /Users/naman/…/Sources/Earshot/TextGrabber.swift → TextGrabber.swift
        s = s.replacingOccurrences(of: #"(?:~|\.{1,2})?(?:/[\w.@-]+)+/([\w.@-]+)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[{}\[\]()<>=;$|\\`*#@&~^"'%+]+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<=\w)_(?=\w)"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<=[a-z])(?=[A-Z])"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }
}

/// Finds the sentence / paragraph / rest-of-text around a character index.
public enum TextUnits {
    public enum Unit: Sendable { case sentence, paragraph, fromHere, section, all }

    public static func range(of unit: Unit, in text: String, at offset: Int) -> NSRange {
        let ns = text as NSString
        let i = max(0, min(offset, max(ns.length - 1, 0)))
        guard ns.length > 0 else { return NSRange(location: 0, length: 0) }
        switch unit {
        case .all:
            return NSRange(location: 0, length: ns.length)
        case .section:
            // Plain text has no markup: a heading is a short line without end punctuation.
            func isHeading(_ r: NSRange) -> Bool {
                let line = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
                return !line.isEmpty && line.count < 80 && !".!?:;,".contains(line.last!)
            }
            var start = ns.paragraphRange(for: NSRange(location: i, length: 0))
            while start.location > 0, !isHeading(start) {
                start = ns.paragraphRange(for: NSRange(location: start.location - 1, length: 0))
            }
            var end = ns.paragraphRange(for: NSRange(location: i, length: 0))
            while NSMaxRange(end) < ns.length {
                let next = ns.paragraphRange(for: NSRange(location: NSMaxRange(end), length: 0))
                if isHeading(next) { break }
                end = next
            }
            return NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        case .paragraph:
            return ns.paragraphRange(for: NSRange(location: i, length: 0))
        case .sentence, .fromHere:
            let para = ns.paragraphRange(for: NSRange(location: i, length: 0))
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            let sentence = NSRange(tokenizer.tokenRange(at: String.Index(utf16Offset: i, in: text)), in: text)
            let start = max(para.location, sentence.location)
            if unit == .sentence {
                let end = min(NSMaxRange(para), NSMaxRange(sentence))
                return NSRange(location: start, length: max(end - start, 0))
            }
            return NSRange(location: start, length: ns.length - start)
        }
    }

    /// `text` from the start of the sentence at `offset` (UTF-16) on.
    public static func fromSentence(in text: String, at offset: Int) -> String {
        let start = range(of: .sentence, in: text, at: offset).location
        // Only a list number or bullet before it: that belongs to the sentence.
        guard (text as NSString).substring(to: start).contains(where: \.isLetter) else { return text }
        return (text as NSString).substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func substring(_ unit: Unit, in text: String, at offset: Int) -> String {
        let r = range(of: unit, in: text, at: offset)
        return (text as NSString).substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
