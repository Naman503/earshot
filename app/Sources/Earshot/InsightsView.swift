import Charts
import EarshotCore
import SwiftUI

/// Settings ▸ Insights: how much, when and what you listen to.
struct InsightsTab: View {
    @EnvironmentObject var store: InsightsStore
    @EnvironmentObject var queue: ListeningQueue
    @EnvironmentObject var settings: Settings
    @State private var range: Range = .week
    @State private var hoverDay: Date?
    @State private var hoverHour: Int?
    @State private var confirmClear = false
    /// Off for an offscreen render (a scroll view renders blank there).
    var scrolling = true

    init(scrolling: Bool = true, hoverDay: Date? = nil, hoverHour: Int? = nil) {
        self.scrolling = scrolling
        _hoverDay = State(initialValue: hoverDay)
        _hoverHour = State(initialValue: hoverHour)
    }

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today", week = "7 days", month = "30 days", all = "All time"
        var id: String { rawValue }
        var days: Int? { switch self { case .today: 1; case .week: 7; case .month: 30; case .all: nil } }
    }

    private var insights: Insights { Insights(store.records) }

    private var since: Date? {
        guard let n = range.days else { return nil }
        let today = Calendar.current.startOfDay(for: Date())
        return Calendar.current.date(byAdding: .day, value: -(n - 1), to: today)
    }

    var body: some View {
        let all = insights
        let rs = all.records(since: since)
        let t = Insights.totals(rs)
        let page = VStack(alignment: .leading, spacing: 18) {
                Picker("Period", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if store.records.isEmpty {
                    ContentUnavailableView("Nothing yet", systemImage: "chart.bar.xaxis",
                                           description: Text("Stats start with your next reading."))
                        .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    tiles(t, all: all)
                    dayChart(all)
                    hourChart(all.hours(rs), empty: rs.isEmpty)
                    HStack(alignment: .top, spacing: 16) {
                        shares("Where it comes from", all.apps(rs))
                        shares("What you listen to", all.kinds(rs))
                    }
                }
                footer
            }
            .padding(20)
        Group {
            if scrolling { ScrollView { page } } else { page }
        }
        .confirmationDialog("Clear all listening history?", isPresented: $confirmClear) {
            Button("Clear history", role: .destructive) { store.clearAll() }
        } message: {
            Text("The Insights page starts again from zero. This can't be undone.")
        }
    }

    // MARK: Tiles

    private func tiles(_ t: Insights.Totals, all: Insights) -> some View {
        let streak = all.streaks()
        let pace = all.pace
        let waiting = queue.waiting
        let queueWords = waiting.reduce(0) { $0 + SessionTranscript.speakable($1.text).split(whereSeparator: \.isWhitespace).count }
        let wpm = pace ?? 170 * settings.speed
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                tile("Listened", Insights.duration(t.seconds), "\(t.readings) reading\(t.readings == 1 ? "" : "s")")
                tile("Words heard", t.words.formatted(), t.readings > 0 ? "about \((t.words / max(t.readings, 1)).formatted()) per reading" : "—")
                tile("Reading it yourself", Insights.duration(t.readingSeconds),
                     t.savedSeconds >= 60 ? "listening saved \(Insights.duration(t.savedSeconds))" : "at \(Int(Insights.readingWPM)) words a minute")
                tile("Finished", t.readings > 0 ? "\(Int((t.completion * 100).rounded()))%" : "—",
                     t.skips > 0 ? "\(t.skips) skip\(t.skips == 1 ? "" : "s")" : "read to the end")
            }
            HStack(spacing: 12) {
                tile("Your pace", pace.map { "\(Int($0)) wpm" } ?? "—",
                     pace.map { String(format: "%.1f× reading speed", $0 / Insights.readingWPM) } ?? "after a few readings")
                tile("Streak", "\(streak.current) day\(streak.current == 1 ? "" : "s")", "best \(streak.longest)")
                tile("Busiest hour", busiestHour(all.hours(all.records(since: since))) ?? "—", "when you listen most")
                tile("Waiting to hear", waiting.isEmpty ? "None" : "\(waiting.count) repl\(waiting.count == 1 ? "y" : "ies")",
                     waiting.isEmpty ? "listening queue is empty" : "about \(Insights.duration(Double(queueWords) / wpm * 60)) at your pace")
            }
        }
    }

    private func tile(_ title: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func busiestHour(_ hours: [(hour: Int, totals: Insights.Totals)]) -> String? {
        guard let top = hours.max(by: { $0.totals.seconds < $1.totals.seconds }), top.totals.readings > 0 else { return nil }
        return Self.hourName(top.hour)
    }

    static func hourName(_ h: Int) -> String {
        let suffix = h < 12 ? "am" : "pm"
        let n = h % 12 == 0 ? 12 : h % 12
        return "\(n) \(suffix)"
    }

    // MARK: Charts

    private func dayChart(_ all: Insights) -> some View {
        let count = range == .month || range == .all ? 30 : 14
        let days = all.days(count)
        let selected = hoverDay.flatMap { d in days.first { Calendar.current.isDate($0.day, inSameDayAs: d) } }
        return card("Minutes listened per day", note: "last \(count) days") {
            Chart(days) { d in
                BarMark(x: .value("Day", d.day, unit: .day), y: .value("Minutes", d.totals.seconds / 60), width: .ratio(0.7))
                    .cornerRadius(4)
                    .foregroundStyle(Color.accentColor.opacity(selected == nil || selected?.day == d.day ? 1 : 0.45))
                if let s = selected, s.day == d.day {
                    RuleMark(x: .value("Day", s.day, unit: .day))
                        .foregroundStyle(.clear)
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                            tooltip(s.day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)),
                                    s.totals.readings == 0 ? "Nothing heard" : "\(Insights.duration(s.totals.seconds)) · \(s.totals.readings) reading\(s.totals.readings == 1 ? "" : "s")",
                                    s.totals.readings == 0 ? "" : "\(s.totals.words.formatted()) words")
                        }
                }
            }
            .chartXSelection(value: $hoverDay)
            .chartXAxis { AxisMarks(values: .stride(by: .day, count: count > 14 ? 5 : 2)) { _ in
                AxisValueLabel(format: .dateTime.day().month(.abbreviated)) } }
            .chartYAxis { AxisMarks { v in AxisGridLine().foregroundStyle(.quaternary); AxisValueLabel() } }
            .chartYAxisLabel("min")
            .frame(height: 170)
        }
    }

    private func hourChart(_ hours: [(hour: Int, totals: Insights.Totals)], empty: Bool) -> some View {
        let selected = hoverHour.flatMap { h in hours.first { $0.hour == h } }
        return card("When you listen", note: "readings by hour, \(range.rawValue.lowercased())") {
            if empty {
                Text("No readings in this period.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Chart(hours, id: \.hour) { h in
                    BarMark(x: .value("Hour", h.hour), y: .value("Readings", h.totals.readings), width: .fixed(14))
                        .cornerRadius(4)
                        .foregroundStyle(Color.accentColor.opacity(selected == nil || selected?.hour == h.hour ? 1 : 0.45))
                    if let s = selected, s.hour == h.hour {
                        RuleMark(x: .value("Hour", s.hour))
                            .foregroundStyle(.clear)
                            .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                tooltip("\(Self.hourName(s.hour))–\(Self.hourName((s.hour + 1) % 24))",
                                        "\(s.totals.readings) reading\(s.totals.readings == 1 ? "" : "s")",
                                        Insights.duration(s.totals.seconds) + " listened")
                            }
                    }
                }
                .chartXSelection(value: $hoverHour)
                .chartXScale(domain: -0.5...23.5)
                .chartXAxis { AxisMarks(values: [0, 6, 12, 18]) { v in
                    AxisValueLabel { if let h = v.as(Int.self) { Text(Self.hourName(h)) } } } }
                .chartYAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(.quaternary); AxisValueLabel() } }
                .frame(height: 140)
            }
        }
    }

    private func shares(_ title: String, _ items: [Insights.Share]) -> some View {
        let top = Array(items.prefix(6))
        let most = top.map(\.totals.seconds).max() ?? 1
        return card(title, note: "by time listened") {
            if top.isEmpty {
                Text("No readings in this period.").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(top) { s in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(s.name).lineLimit(1)
                            Spacer()
                            Text("\(Insights.duration(s.totals.seconds)) · \(s.totals.readings)×")
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        .font(.callout)
                        GeometryReader { g in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.accentColor)
                                .frame(width: max(4, g.size.width * s.totals.seconds / max(most, 1)))
                        }
                        .frame(height: 6)
                    }
                    .help("\(s.totals.words.formatted()) words, \(Int((s.totals.completion * 100).rounded()))% finished")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func card<Content: View>(_ title: String, note: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func tooltip(_ title: String, _ line1: String, _ line2: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold))
            Text(line1).font(.caption)
            Text(line2).font(.caption).foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .shadow(radius: 2)
    }

    private var footer: some View {
        HStack {
            Text("Kept only on this Mac: times, word counts and app names — never the text.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Show file") { NSWorkspace.shared.activateFileViewerSelecting([store.fileURL]) }
                .disabled(store.records.isEmpty)
            Button("Clear history…") { confirmClear = true }
                .disabled(store.records.isEmpty)
        }
    }
}
