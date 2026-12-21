import Foundation

/// One reading, as it went: kept for the Insights page. Only counts and
/// names are kept, never the text itself.
public struct ListenRecord: Codable, Equatable, Sendable {
    public var start: Date
    /// Time the voice was actually playing (pauses and waits left out).
    public var seconds: Double
    /// Words heard, and words in the whole text.
    public var words: Int
    public var totalWords: Int
    /// Read to the end (rather than stopped part-way).
    public var finished: Bool
    public var kind: ListenKind
    /// The app it came from (the app in front for taps).
    public var app: String
    public var speed: Double
    /// Sentence or paragraph skips during it.
    public var skips: Int

    public init(start: Date, seconds: Double, words: Int, totalWords: Int, finished: Bool,
                kind: ListenKind, app: String, speed: Double, skips: Int) {
        self.start = start; self.seconds = seconds; self.words = words; self.totalWords = totalWords
        self.finished = finished; self.kind = kind; self.app = app; self.speed = speed; self.skips = skips
    }
}

public enum ListenKind: String, Codable, CaseIterable, Sendable {
    case page, clipboard, notification, claudeReply, autoRead, summary, again

    public var title: String {
        switch self {
        case .page: "Text on screen"
        case .clipboard: "Clipboard"
        case .notification: "Notifications"
        case .claudeReply: "Claude replies"
        case .autoRead: "Auto-read"
        case .summary: "Summaries"
        case .again: "Read again"
        }
    }

    /// What kind of reading a reader `source` is; nil for ones that aren't
    /// counted (tests, samples, the few-word "done" cue).
    public static func of(source: String) -> ListenKind? {
        let s = source.lowercased()
        if ["cue", "sample", "--say"].contains(s) || s.contains("test") { return nil }
        if s.hasPrefix("notification") { return .notification }
        if s == "clipboard" { return .clipboard }
        if ["queue", "latest reply", "what's needed", "auto-read reply"].contains(s) { return .claudeReply }
        if s.hasPrefix("auto-read summary") || s.hasPrefix("summary") || s == "page after summary" { return .summary }
        if s.hasPrefix("auto-read") { return .autoRead }
        if s == "read again" { return .again }
        return .page
    }
}

/// Totals and breakdowns for the Insights page.
public struct Insights {
    /// Average silent reading speed of adults, words per minute.
    public static let readingWPM = 238.0

    public struct Totals: Equatable {
        public var readings = 0
        public var seconds = 0.0
        public var words = 0
        public var finished = 0
        public var skips = 0
        /// How long reading these words yourself would take.
        public var readingSeconds: Double { Double(words) / Insights.readingWPM * 60 }
        /// Positive: listening was quicker than reading would have been.
        public var savedSeconds: Double { readingSeconds - seconds }
        public var completion: Double { readings == 0 ? 0 : Double(finished) / Double(readings) }
        /// Words heard per minute of listening.
        public var listeningWPM: Double? { seconds >= 30 ? Double(words) / seconds * 60 : nil }
    }

    public struct Day: Identifiable, Equatable {
        public var day: Date
        public var totals: Totals
        public var id: Date { day }
    }

    public struct Share: Identifiable, Equatable {
        public var name: String
        public var totals: Totals
        public var id: String { name }
    }

    public let records: [ListenRecord]
    public let calendar: Calendar

    public init(_ records: [ListenRecord], calendar: Calendar = .current) {
        self.records = records.sorted { $0.start < $1.start }
        self.calendar = calendar
    }

    public static func totals(_ rs: [ListenRecord]) -> Totals {
        var t = Totals()
        for r in rs {
            t.readings += 1
            t.seconds += r.seconds
            t.words += r.words
            t.finished += r.finished ? 1 : 0
            t.skips += r.skips
        }
        return t
    }

    public func records(since: Date?) -> [ListenRecord] {
        guard let since else { return records }
        return records.filter { $0.start >= since }
    }

    /// One entry per day for the last `count` days (today last), empty days included.
    public func days(_ count: Int, now: Date = Date()) -> [Day] {
        let today = calendar.startOfDay(for: now)
        let grouped = Dictionary(grouping: records) { calendar.startOfDay(for: $0.start) }
        return (0..<count).reversed().compactMap { back in
            guard let day = calendar.date(byAdding: .day, value: -back, to: today) else { return nil }
            return Day(day: day, totals: Self.totals(grouped[day] ?? []))
        }
    }

    /// Readings by hour of the day (0–23), all 24 hours.
    public func hours(_ rs: [ListenRecord]) -> [(hour: Int, totals: Totals)] {
        let grouped = Dictionary(grouping: rs) { calendar.component(.hour, from: $0.start) }
        return (0..<24).map { ($0, Self.totals(grouped[$0] ?? [])) }
    }

    /// Most-listened apps first.
    public func apps(_ rs: [ListenRecord]) -> [Share] {
        Dictionary(grouping: rs, by: \.app).map { Share(name: $0.key, totals: Self.totals($0.value)) }
            .sorted { $0.totals.seconds > $1.totals.seconds }
    }

    public func kinds(_ rs: [ListenRecord]) -> [Share] {
        Dictionary(grouping: rs, by: \.kind).map { Share(name: $0.key.title, totals: Self.totals($0.value)) }
            .sorted { $0.totals.seconds > $1.totals.seconds }
    }

    /// Days in a row with some listening, ending today (or yesterday, when
    /// nothing has been heard yet today); and the longest run ever.
    public func streaks(now: Date = Date()) -> (current: Int, longest: Int) {
        let days = Set(records.map { calendar.startOfDay(for: $0.start) })
        guard !days.isEmpty else { return (0, 0) }
        var longest = 0, run = 0
        var previous: Date?
        for d in days.sorted() {
            if let p = previous, calendar.date(byAdding: .day, value: 1, to: p) == d { run += 1 } else { run = 1 }
            longest = max(longest, run)
            previous = d
        }
        var current = 0
        var day = calendar.startOfDay(for: now)
        if !days.contains(day) { day = calendar.date(byAdding: .day, value: -1, to: day) ?? day }
        while days.contains(day) {
            current += 1
            day = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        }
        return (current, longest)
    }

    /// Your own listening pace (words a minute), from the last 50 readings.
    public var pace: Double? { Self.totals(Array(records.suffix(50))).listeningWPM }

    /// Minutes, hours: "45 s", "12 min", "1 h 05 min".
    public static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s) s" }
        let m = s / 60
        if m < 60 { return "\(m) min" }
        return String(format: "%d h %02d min", m / 60, m % 60)
    }
}
