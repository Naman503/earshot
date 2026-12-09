import AppKit
import EarshotCore

/// Keeps a line per reading in ~/Library/Application Support/Earshot/insights.jsonl
/// (counts and app names only, never the text) and feeds the Insights page.
@MainActor
final class InsightsStore: ObservableObject {
    @Published private(set) var records: [ListenRecord] = []

    private let file: URL
    private let saving: Bool
    private let io = DispatchQueue(label: "earshot.insights", qos: .utility)

    /// The reading in progress.
    private struct Open {
        var start: Date
        var kind: ListenKind
        var app: String
        var words: [Int]
        var startAt: Int
        var skips = 0
        var heard: TimeInterval = 0
        var speakingSince: Date?
    }
    private var open: Open?
    /// For a reading carried on after a notification: what it was.
    private var last: (kind: ListenKind, app: String)?

    init(saving: Bool, file custom: URL? = nil) {
        self.saving = saving
        let dir = custom?.deletingLastPathComponent() ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Earshot")
        file = custom ?? dir.appendingPathComponent("insights.jsonl")
        guard saving else { return }
        let file = self.file
        io.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let loaded = ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
                .split(separator: "\n").compactMap { try? decoder.decode(ListenRecord.self, from: Data($0.utf8)) }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.records = loaded + self.records } }
        }
    }

    // MARK: Recording (called by the reader)

    func begin(source: String, parts: [String], startAt: Int) {
        guard saving else { return }
        let kind: ListenKind
        let app: String
        if source == "resumed", let last {
            (kind, app) = last
        } else {
            guard let k = ListenKind.of(source: source) else { open = nil; return }
            kind = k
            switch k {
            case .notification: app = "Notifications"
            case .clipboard: app = "Clipboard"
            case .claudeReply where source != "auto-read reply": app = "Claude"
            default:
                let front = NSWorkspace.shared.frontmostApplication
                app = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? "Earshot" : (front?.localizedName ?? "Other")
            }
        }
        let counts = parts.map { $0.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
        open = Open(start: Date(), kind: kind, app: app, words: counts, startAt: startAt)
        if kind != .notification { last = (kind, app) }
    }

    func speaking(_ on: Bool) {
        guard var o = open else { return }
        if on, o.speakingSince == nil { o.speakingSince = Date() }
        if !on, let since = o.speakingSince { o.heard += Date().timeIntervalSince(since); o.speakingSince = nil }
        open = o
    }

    func skipped() { open?.skips += 1 }

    /// The reading ended at chunk `index` (== count when it finished).
    func end(index: Int, speed: Double) {
        speaking(false)
        guard let o = open else { return }
        open = nil
        let total = o.words.reduce(0, +)
        let finished = index >= o.words.count
        let lo = min(o.startAt, o.words.count), hi = max(lo, min(index, o.words.count))
        let heardWords = o.words[lo..<hi].reduce(0, +)
        // Very short stops (a mistaken tap) aren't readings.
        guard o.heard >= 1.5 || finished else { return }
        let r = ListenRecord(start: o.start, seconds: o.heard, words: heardWords, totalWords: total, finished: finished,
                             kind: o.kind, app: o.app, speed: speed, skips: o.skips)
        records.append(r)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(r) else { return }
        let file = self.file
        io.async {
            let line = data + Data("\n".utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(line); try? h.close()
            } else {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? line.write(to: file)
            }
        }
    }

    /// Test only: a month of made-up readings (in memory, never saved).
    func debugFill() {
        var rng = SystemRandomNumberGenerator()
        let cal = Calendar.current
        let apps = ["Claude", "Claude", "Claude", "Brave Browser", "Brave Browser", "Notifications", "Clipboard", "Preview"]
        var out: [ListenRecord] = []
        for back in 0..<30 where Int.random(in: 0..<10, using: &rng) < 8 {
            let day = cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: Date()))!
            for _ in 0..<Int.random(in: 2...14, using: &rng) {
                let hour = [9, 10, 11, 12, 14, 15, 16, 17, 21, 22, 23].randomElement(using: &rng)!
                let start = cal.date(byAdding: .minute, value: hour * 60 + Int.random(in: 0..<60, using: &rng), to: day)!
                guard start < Date() else { continue }
                let app = apps.randomElement(using: &rng)!
                let total = Int.random(in: 40...900, using: &rng)
                let done = Int.random(in: 0..<10, using: &rng) < 7
                let words = done ? total : total * Int.random(in: 10...90, using: &rng) / 100
                let kind: ListenKind = app == "Notifications" ? .notification : app == "Clipboard" ? .clipboard : (app == "Claude" && Bool.random(using: &rng) ? .claudeReply : .page)
                out.append(ListenRecord(start: start, seconds: Double(words) / 400 * 60, words: words, totalWords: total, finished: done,
                                        kind: kind, app: app, speed: 2.4, skips: Int.random(in: 0...2, using: &rng)))
            }
        }
        records = out.sorted { $0.start < $1.start }
    }

    func clearAll() {
        records = []
        let file = self.file
        io.async { try? FileManager.default.removeItem(at: file) }
    }

    var fileURL: URL { file }

    /// "Today: 14 min · 9 readings" for the menu.
    var todayLine: String? {
        let today = Calendar.current.startOfDay(for: Date())
        let t = Insights.totals(records.filter { $0.start >= today })
        guard t.readings > 0 else { return nil }
        return "Today: \(Insights.duration(t.seconds)) listened · \(t.readings) reading\(t.readings == 1 ? "" : "s")"
    }
}
