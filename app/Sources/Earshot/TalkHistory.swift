import AppKit
import EarshotCore
import SwiftUI

/// The words of voice conversations: the one that's on, and earlier ones. Files only this
/// user can read, on this Mac, not in backups, deleted after 30 days or when you say so.
@MainActor
final class TalkHistory: ObservableObject {
    struct Past: Identifiable, Hashable { let id: URL; let date: Date; let title: String }

    @Published private(set) var now: [TalkRecord] = []
    /// What Claude is saying, while it's still being written.
    @Published var live = ""
    @Published private(set) var past: [Past] = []

    /// Goes up with every new conversation.
    private(set) var number = 0
    /// Opens a session in the Claude app; those in `opening` do so once they're done.
    var open: (String) -> Void = { _ in }
    @Published var opening: Set<String> = []

    /// nil: nothing is kept (a test copy).
    var folder: URL?
    private var file: URL?
    private let io = DispatchQueue(label: "earshot.talks", qos: .utility)
    private static let keep: TimeInterval = 30 * 86400

    init() {
        folder = AppDelegate.isSecondCopy ? nil : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Earshot/conversations")
        prune()
    }

    func begin() {
        number += 1
        now = []
        live = ""
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        file = folder?.appendingPathComponent(f.string(from: Date()) + ".jsonl")
        prune()
    }

    func add(_ kind: TalkRecord.Kind, _ text: String, session: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // The same step again says nothing new.
        if kind == .step, now.suffix(4).contains(where: { $0.kind == .step && $0.text == text && $0.session == session }) { return }
        let r = TalkRecord(kind, text, session: session)
        now.append(r)
        guard let file else { return }
        io.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: file.path) {
                var dir = file.deletingLastPathComponent()
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var v = URLResourceValues()
                v.isExcludedFromBackup = true
                try? dir.setResourceValues(v)
                guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    Log.write("talk: the conversation couldn't be kept")
                    return
                }
            }
            guard let h = try? FileHandle(forWritingTo: file) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: r.line)
        }
    }

    /// Reads the list again, newest first.
    func refresh() {
        guard let folder else { return }
        io.async { [weak self] in
            let found = Self.files(folder).compactMap { f -> Past? in
                let all = TalkRecord.read((try? Data(contentsOf: f)) ?? Data())
                guard let first = all.first else { return nil }
                return Past(id: f, date: first.time, title: String((all.first { $0.kind == .you } ?? first).text.prefix(80)))
            }.sorted { $0.date > $1.date }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.past = found } }
        }
    }

    func read(_ p: Past) -> [TalkRecord] { TalkRecord.read((try? Data(contentsOf: p.id)) ?? Data()) }

    func delete(_ which: [Past]) {
        let files = which.map(\.id)
        if let file, files.contains(file) { self.file = nil }
        remove { files }
    }

    /// Every one there is, listed or not, and the one that's on.
    func deleteAll() {
        guard let folder else { return }
        file = nil
        now = []
        remove { Self.files(folder) }
    }

    /// The list then shows whatever couldn't be deleted.
    private func remove(_ which: @escaping @Sendable () -> [URL]) {
        io.async {
            for f in which() {
                do { try FileManager.default.removeItem(at: f) } catch { Log.write("talk: a conversation couldn't be deleted (\((error as NSError).code))") }
            }
        }
        refresh()
    }

    private func prune() {
        guard let folder else { return }
        io.async {
            let old = Date().addingTimeInterval(-Self.keep)
            for f in Self.files(folder) where ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()) < old {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    private nonisolated static func files(_ folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.pathExtension == "jsonl" }
    }

    #if TEST_COMMANDS
    func waitUntilKept() { io.sync {} }
    #endif
}

/// The conversation as text, newest at the bottom.
struct TalkLines: View {
    @ObservedObject var history: TalkHistory
    let lines: [TalkRecord], live: String

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(lines) { l in
                        TalkLine(kind: l.kind, text: l.text)
                        if let s = l.session { OpenInClaude(id: s, history: history).padding(.leading, 18).padding(.top, -6) }
                    }
                    if !live.isEmpty { TalkLine(kind: .claude, text: live) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(12)
            }
            .onAppear { scroll.scrollTo("end", anchor: .bottom) }
            .onChange(of: lines.count) { scroll.scrollTo("end", anchor: .bottom) }
            .onChange(of: live) { scroll.scrollTo("end", anchor: .bottom) }
        }
    }
}

/// While the session is still working it opens later; pressed again, it doesn't.
struct OpenInClaude: View {
    let id: String
    @ObservedObject var history: TalkHistory

    var body: some View {
        let waits = history.opening.contains(id)
        Button { history.open(id) } label: { Label(waits ? "Opens when it's done" : "Open in Claude", systemImage: waits ? "clock" : "arrow.up.forward.app") }
            .buttonStyle(TalkButton())
            .help(waits ? "Press again to leave it" : "Show this session in the Claude app")
    }
}

private struct TalkLine: View {
    let kind: TalkRecord.Kind, text: String

    var body: some View {
        if kind == .step {
            Label(text, systemImage: "gearshape").font(.system(size: 11)).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind == .you ? "You" : kind == .claude ? "Claude" : "What it found")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(kind == .you ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(text).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Earlier conversations.
struct TalkHistoryView: View {
    @ObservedObject var history: TalkHistory
    @State private var chosen: TalkHistory.Past?
    @State private var lines: [TalkRecord] = []
    @State private var asking = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(history.past, selection: $chosen) { p in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.title).lineLimit(2)
                        Text(p.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(p)
                }
                Divider()
                HStack {
                    Button("Delete") { if let c = chosen { history.delete([c]) } }.disabled(chosen == nil)
                    Spacer()
                    Button("Delete all…") { asking = true }.disabled(history.past.isEmpty)
                }
                .controlSize(.small).padding(8)
            }
            .frame(width: 240)
            Divider()
            VStack(spacing: 0) {
                if chosen == nil {
                    Text(history.past.isEmpty ? "No voice conversations yet." : "Choose a conversation.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { TalkLines(history: history, lines: lines, live: "").id(chosen) }
                Divider()
                Text("Kept only on this Mac, for 30 days. What you say in a conversation still goes to Claude as text, so it can answer.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if chosen == nil { chosen = history.past.first } }
        .onChange(of: chosen) { lines = chosen.map(history.read) ?? [] }
        .onChange(of: history.past) { if chosen == nil || !history.past.contains(where: { $0 == chosen }) { chosen = history.past.first } }
        .confirmationDialog("Delete all voice conversations from this Mac?", isPresented: $asking) {
            Button("Delete all", role: .destructive) { history.deleteAll() }
        } message: { Text("This can't be undone.") }
    }
}
