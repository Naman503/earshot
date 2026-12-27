import Foundation

/// Where each word of a reading stands in the page's text, worked out for the
/// whole reading at once.
///
/// Looking for one word after another had to guess at every repeated phrase,
/// and a wrong guess sent the highlight somewhere else on the page. Lining up
/// the whole reading leaves nothing to guess: the words keep their order, so
/// the highlight can only move forward with the voice.
public struct ReadingMap {
    public enum Spot: Equatable {
        /// The word itself.
        case word(NSRange)
        /// Said differently from how it's written: the place on the page it belongs to.
        case near(NSRange)
        /// This part of the reading isn't on the page.
        case missing
    }

    struct Token { let hash: UInt64; let range: NSRange }

    private let sentences: [[Token]]
    private let firstToken: [Int]  // of each sentence, among all the reading's words
    private let page: [Token]
    /// For each word of the reading, its word on the page (-1: none).
    private var at: [Int]

    /// `start`: where in the page's text the reading began, when known. It
    /// settles which of two identical texts is being read; otherwise it's the
    /// later one (chats are read near their end).
    public init(sentences texts: [String], page text: String, start: Int? = nil) {
        sentences = texts.map(Self.tokens)
        var count = 0
        firstToken = sentences.map { s in defer { count += s.count }; return count }
        page = Self.tokens(text)
        at = Array(repeating: -1, count: count)
        let said = sentences.flatMap { $0 }
        let from = start.map { s in page.firstIndex { NSMaxRange($0.range) > s } ?? page.count }
        anchor(said, from: from)
        fill(said, from: from)
        dropStrays()
    }

    /// The share of the reading's words found on the page.
    public var found: Double { at.isEmpty ? 0 : Double(at.lazy.filter { $0 >= 0 }.count) / Double(at.count) }

    /// Words further than this from any found word aren't placed near it.
    private static let reach = 12

    /// Where the words at `range` (UTF-16) of a sentence are.
    public func spot(sentence: Int, range: NSRange) -> Spot {
        guard sentences.indices.contains(sentence) else { return .missing }
        let own = sentences[sentence]
        guard let first = own.firstIndex(where: { NSMaxRange($0.range) > range.location }) else { return .missing }
        let base = firstToken[sentence]
        var hits: [Int] = []
        for k in first..<own.count where k == first || own[k].range.location < NSMaxRange(range) {
            let j = at[base + k]
            if j >= 0, hits.last.map({ j - $0 <= 2 }) ?? true { hits.append(j) }
        }
        if let a = hits.first, let b = hits.last { return .word(NSUnionRange(page[a].range, page[b].range)) }

        let i = base + first
        let before = stride(from: i - 1, through: max(0, i - Self.reach), by: -1).first { at[$0] >= 0 }
        let after = (i + 1..<max(i + 1, min(at.count, i + Self.reach + 1))).first { at[$0] >= 0 }
        if let before, let after {
            // Between two words that were found: as far along on the page as in the voice.
            let gap = at[after] - at[before], words = after - before
            guard gap > 1, gap <= words * 3 + 6 else { return .near(page[at[before]].range) }
            let j = at[before] + min(gap - 1, max(1, gap * (i - before) / words))
            return .near(page[j].range)
        }
        return (before ?? after).map { .near(page[at[$0]].range) } ?? .missing
    }

    // MARK: Lining up

    /// Finds the three-word phrases the reading and the page share, and the
    /// best run of them that is in order in both.
    private mutating func anchor(_ said: [Token], from start: Int?) {
        guard said.count >= 3, page.count >= 3 else { return }
        func phrase(_ t: [Token], _ i: Int) -> UInt64 {
            (t[i].hash &* 31 &+ t[i + 1].hash) &* 31 &+ t[i + 2].hash
        }
        var places: [UInt64: [Int]] = [:]
        for i in 0...(said.count - 3) { places[phrase(said, i), default: []].append(i) }
        let onPage = (0...(page.count - 3)).map { phrase(page, $0) }
        // Phrases that stand in many places say little and cost a lot: leave
        // them to `fill`, unless there's nothing else.
        var times: [UInt64: Int] = [:]
        for p in onPage { if let n = places[p]?.count { times[p, default: 0] += n } }
        let rare = times.contains { $0.value <= 40 } ? 40 : Int.max
        var matches: [(i: Int, j: Int)] = []
        for (j, p) in onPage.enumerated() {
            guard let n = times[p], n <= rare, let list = places[p] else { continue }
            for i in list.prefix(12) { matches.append((i, j)) }
            if matches.count > 60_000 { break }
        }
        guard !matches.isEmpty else { return }

        var score = [Double](repeating: 0, count: matches.count)
        var previous = [Int](repeating: -1, count: matches.count)
        var best = 0
        for m in matches.indices {
            let (i, j) = matches[m]
            // Starting here: better the closer to where the reading began.
            score[m] = 1 + (start.map { -0.3 * log2(1 + abs(Double(j - i - $0))) } ?? 0.01 * Double(j) / Double(page.count))
            for p in stride(from: m - 1, through: max(0, m - 80), by: -1) {
                let di = i - matches[p].i, dj = j - matches[p].j
                guard di > 0, dj > 0 else { continue }
                // Leaving something out costs a little, a far leap several phrases.
                let s = score[p] + 1 - (di == dj ? 0.1 * log2(Double(di)) : 0.3 * log2(1 + abs(Double(dj - di))))
                if s > score[m] { score[m] = s; previous[m] = p }
                if di == 1, dj == 1 { break }
            }
            if score[m] >= score[best] { best = m }
        }
        var m = best
        while m >= 0 {
            let (i, j) = matches[m]
            for k in 0..<3 where at[i + k] < 0 { at[i + k] = j + k }
            m = previous[m]
        }
        // Overlapping phrases can disagree by a word or two: keep the order strict.
        var last = -1
        for i in at.indices where at[i] >= 0 {
            if at[i] <= last { at[i] = -1 } else { last = at[i] }
        }
    }

    /// The words between, before and after the phrases found.
    private mutating func fill(_ said: [Token], from start: Int?) {
        guard let first = at.firstIndex(where: { $0 >= 0 }), let last = at.lastIndex(where: { $0 >= 0 }) else {
            wholePhrase(said, from: start)
            return
        }
        var i = first
        while i < last {
            var next = i + 1
            while at[next] < 0 { next += 1 }
            if next > i + 1, at[next] > at[i] + 1 {
                walk(said, from: i, to: next, step: 1)
                // From the other side for what's left.
                var left = next - 1
                while left > i, at[left] < 0 { left -= 1 }
                if left < next - 1 { walk(said, from: next, to: left, step: -1) }
            }
            i = next
        }
        walk(said, from: first, to: -1, step: -1)
        walk(said, from: last, to: said.count, step: 1)
    }

    /// Any two chats share phrases ("I'll check the log"): on another chat up to
    /// a sixth of a reading was "found", and that chat was highlighted and
    /// scrolled. With most of the reading missing, words count only where at
    /// least half of those around them are there too, and just as close
    /// together (a chat that keeps only part of its messages on the page has
    /// whole paragraphs, not scraps).
    private mutating func dropStrays() {
        guard found < 0.45 else { return }
        let all = at
        for i in all.indices where all[i] >= 0 {
            let around = max(0, i - Self.reach)..<min(all.count, i + Self.reach + 1)
            let together = around.count { all[$0] >= 0 && abs((all[$0] - all[i]) - ($0 - i)) <= Self.reach / 2 }
            // At the reading's ends there are fewer around: one phrase isn't enough there either.
            if together < max((around.count + 1) / 2, min(10, all.count / 2)) { at[i] = -1 }
        }
    }

    /// Goes on word by word from one that's found, allowing for a few that
    /// differ; stops once the two texts no longer say the same.
    private mutating func walk(_ said: [Token], from: Int, to: Int, step: Int) {
        var i = from + step, j = at[from] + step, missed = 0
        let end = to >= 0 && to < said.count ? at[to] : (step > 0 ? page.count : -1)
        while i != to, missed < 5 {
            var k = j, looked = 0
            while k != end, looked < 5 + missed, page[k].hash != said[i].hash { k += step; looked += 1 }
            if k != end, looked < 5 + missed {
                at[i] = k
                j = k + step
                missed = 0
            } else { missed += 1 }
            i += step
            if j == end { break }
        }
    }

    /// Too short for phrases ("Yes.", "Fixed it"): all of it, in one piece,
    /// nearest to where the reading began.
    private mutating func wholePhrase(_ said: [Token], from start: Int?) {
        guard !said.isEmpty, said.count <= 6, page.count >= said.count else { return }
        let fits = (0...(page.count - said.count)).filter { j in said.indices.allSatisfy { page[j + $0].hash == said[$0].hash } }
        guard let j = start.map({ s in fits.min { abs($0 - s) < abs($1 - s) } }) ?? fits.last else { return }
        for k in said.indices { at[k] = j + k }
    }

    // MARK: Words

    /// Runs of letters and digits, compared without case.
    static func tokens(_ text: String) -> [Token] {
        var out: [Token] = []
        var hash: UInt64 = 0, from = 0, position = 0
        func close() {
            if hash != 0 { out.append(Token(hash: hash, range: NSRange(location: from, length: position - from))) }
            hash = 0
        }
        for u in text.unicodeScalars {
            var v = u.value
            let inWord: Bool
            if v < 128 {
                if v >= 65, v <= 90 { v += 32 }
                inWord = (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            } else {
                switch u.properties.generalCategory {
                case .uppercaseLetter, .titlecaseLetter:
                    v = u.properties.lowercaseMapping.unicodeScalars.first?.value ?? v
                    inWord = true
                case .lowercaseLetter, .modifierLetter, .otherLetter, .nonspacingMark, .spacingMark, .decimalNumber: inWord = true
                default: inWord = false
                }
            }
            if inWord {
                if hash == 0 { hash = 0xcbf2_9ce4_8422_2325; from = position }
                hash = (hash ^ UInt64(v)) &* 0x100_0000_01b3
            } else { close() }
            position += u.value > 0xFFFF ? 2 : 1
        }
        close()
        return out
    }
}
