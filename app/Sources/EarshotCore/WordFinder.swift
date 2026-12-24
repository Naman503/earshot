import Foundation

/// Follows spoken words through a page's text: each word is looked for just
/// after the last one, checked against the words that follow it, so a repeated
/// phrase elsewhere never pulls the highlight away.
public struct WordFinder {
    public let text: NSString
    /// Where the last word ended (or where reading started).
    public private(set) var cursor: Int
    /// A word has been placed since the text was loaded.
    public private(set) var started = false
    /// Words in a row that couldn't be placed.
    public private(set) var misses = 0

    /// Nothing says where reading is in this text (the page was rebuilt and the
    /// words before it aren't there): only a phrase that settles it counts.
    public private(set) var lost = false

    /// The voice skipped: the next word can be anywhere on the page.
    public private(set) var jumped = false

    /// Misses in a row before looking beyond the lines around the last word.
    static let lostAfter = 3
    /// Misses in a row before a lost finder takes a phrase that stands on the page twice.
    static let settleAfter = 8

    /// `cursor`: where reading starts; nil when that isn't known.
    public init(text: String = "", cursor: Int? = 0) {
        self.text = text as NSString
        self.cursor = min(max(cursor ?? 0, 0), self.text.length)
        lost = cursor == nil
    }

    /// Carries on right after `anchor`, the text that came just before (the
    /// page was rebuilt mid-reading). Where it stands twice, the first one from
    /// the cursor on counts, or the last one when lost: chats are read near
    /// their end. False when it isn't in the text.
    @discardableResult
    public mutating func resume(after anchor: String) -> Bool {
        var r = lost ? text.range(of: anchor, options: .backwards)
                     : text.range(of: anchor, range: span(from: cursor, text.length))
        if r.location == NSNotFound { r = text.range(of: anchor, options: .backwards) }
        guard r.location != NSNotFound else { return false }
        cursor = NSMaxRange(r)
        started = true
        lost = false
        misses = 0
        return true
    }

    /// The voice is about to carry on from another place (a skip, a click):
    /// look for that place on the whole page instead of just after the last word.
    public mutating func expectJump() { jumped = true }

    /// The range of `phrase` (a word, or a few short ones shown together), told
    /// apart from its repeats by `next`, the words spoken right after it.
    public mutating func locate(_ phrase: String, next: String) -> NSRange? {
        let words = Self.cores(phrase)
        guard let first = words.first else { return nil }
        let after = Array(words.dropFirst()) + Self.cores(next).prefix(3)
        let far = Array(words.dropFirst()) + Self.cores(next).prefix(Self.farWords)
        guard var range = place(first, then: after, far: far) else {
            misses += 1
            return nil
        }
        for w in words.dropFirst() {
            if let n = wholeWord(w, in: span(from: NSMaxRange(range), 24)) { range = NSUnionRange(range, n) }
        }
        misses = 0
        started = true
        cursor = NSMaxRange(range)
        return range
    }

    // MARK: Searching

    /// Words without the punctuation around them; bare punctuation drops out.
    static func cores(_ s: String) -> [String] {
        s.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }

    private func span(from: Int, _ length: Int) -> NSRange {
        let lo = min(max(from, 0), text.length)
        return NSRange(location: lo, length: min(length, text.length - lo))
    }

    private func span(before end: Int, _ length: Int) -> NSRange {
        let lo = max(0, end - length)
        return NSRange(location: lo, length: end - lo)
    }

    /// Words after it that must match too before going far for a word.
    private static let farWords = 4

    private mutating func place(_ word: String, then after: [String], far: [String]) -> NSRange? {
        if lost {
            guard let r = settled(word, then: far) else { return nil }
            lost = false
            jumped = false
            return r
        }
        if jumped, after.count >= 3, let r = nearest(word, then: far) {
            jumped = false
            return r
        }
        let near = span(from: cursor, 400)
        guard started else {
            // The first word: right where the tapped text starts, then just
            // before it, and only then anywhere on the page. Searching the
            // whole page first let the same phrase in a later message win.
            return search(word, then: after, in: near, strict: true)
                ?? search(word, then: after, in: span(before: cursor, 400), backwards: true, strict: true)
                ?? search(word, then: after, in: span(from: cursor, text.length), strict: true)
                ?? search(word, then: after, in: span(before: cursor, cursor), backwards: true, strict: true)
                ?? search(word, then: after, in: near, strict: false)
        }
        if let r = search(word, then: after, in: near, strict: true)
            ?? search(word, then: after, in: span(from: cursor, 150), strict: false) { return r }
        // Several misses in a row: a long stretch was said differently from how
        // it's written, or left out. Only then look over the whole page, and
        // only for a phrase long enough to be sure of: on a single miss this
        // made the highlight jump to a repeated phrase.
        if misses >= Self.lostAfter, after.count >= 3, let r = nearest(word, then: far) { return r }
        // Nothing confirmed: accept only a match right next to where we are.
        return wholeWord(word, in: span(from: cursor, 40))
    }

    /// The one place on the page where the whole phrase stands. If it keeps
    /// standing in several, the last: chats are read near their end.
    private func settled(_ word: String, then far: [String]) -> NSRange? {
        guard !far.isEmpty,
              let last = search(word, then: far, in: span(from: 0, text.length), backwards: true, strict: true, depth: Self.farWords)
        else { return nil }
        if misses >= Self.settleAfter, far.count >= 3 { return last }
        let first = search(word, then: far, in: span(from: 0, text.length), strict: true, depth: Self.farWords)
        return first == last ? last : nil
    }

    /// The closest place, either way, where the whole phrase stands.
    private func nearest(_ word: String, then far: [String]) -> NSRange? {
        let ahead = search(word, then: far, in: span(from: cursor, text.length), strict: true, depth: Self.farWords)
        let behind = search(word, then: far, in: span(before: cursor, cursor), backwards: true, strict: true, depth: Self.farWords)
        guard let ahead, let behind else { return ahead ?? behind }
        return ahead.location - cursor <= cursor - NSMaxRange(behind) ? ahead : behind
    }

    private func search(_ word: String, then after: [String], in window: NSRange, backwards: Bool = false, strict: Bool, depth: Int = 3) -> NSRange? {
        var rest = window
        while rest.length > 0, let r = wholeWord(word, in: rest, backwards: backwards) {
            if follows(after, from: NSMaxRange(r), strict: strict, depth: depth) { return r }
            rest = Self.remainder(of: rest, past: r, backwards: backwards)
        }
        return nil
    }

    /// Strict: the next words (up to `depth`) come straight after, as a phrase.
    /// Loose: at least two of them come soon after, in order.
    private func follows(_ words: [String], from start: Int, strict: Bool, depth: Int) -> Bool {
        guard !words.isEmpty else { return true }
        var at = start, hits = 0
        for w in words.prefix(strict ? depth : 4) {
            guard let r = wholeWord(w, in: span(from: at, strict ? w.utf16.count + 8 : 60)) else {
                if strict { return false }
                continue
            }
            hits += 1
            at = NSMaxRange(r)
        }
        return strict || hits >= min(2, words.count)
    }

    private func wholeWord(_ word: String, in range: NSRange, backwards: Bool = false) -> NSRange? {
        var rest = range
        while rest.length > 0 {
            let r = text.range(of: word, options: backwards ? [.caseInsensitive, .backwards] : .caseInsensitive, range: rest)
            guard r.location != NSNotFound, r.length > 0 else { return nil }
            if !isLetter(r.location - 1), !isLetter(NSMaxRange(r)) { return r }
            rest = Self.remainder(of: rest, past: r, backwards: backwards)
        }
        return nil
    }

    private static func remainder(of range: NSRange, past hit: NSRange, backwards: Bool) -> NSRange {
        backwards ? NSRange(location: range.location, length: hit.location - range.location)
                  : NSRange(location: NSMaxRange(hit), length: NSMaxRange(range) - NSMaxRange(hit))
    }

    private func isLetter(_ i: Int) -> Bool {
        guard i >= 0, i < text.length, let u = UnicodeScalar(text.character(at: i)) else { return false }
        return CharacterSet.alphanumerics.contains(u)
    }
}
