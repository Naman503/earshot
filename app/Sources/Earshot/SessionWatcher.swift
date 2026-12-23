import AppKit
import EarshotCore

/// Notices when a Claude session finishes a turn, for every session on this
/// Mac and without touching the Claude window: Claude keeps each session's
/// transcript in ~/.claude/projects, and the end of a turn is marked there.
@MainActor
final class SessionWatcher {
    struct Finished: Sendable {
        let session: String
        let title: String
        let text: String
        let id: String
        let at: Date
    }

    var onFinished: ((Finished) -> Void)?
    /// A finished session got a new prompt: its last reply is old news.
    var onResumed: ((String) -> Void)?
    /// The most recent finished reply seen (also from before Earshot started).
    private(set) var latest: Finished?

    private let root: URL
    private let work = DispatchQueue(label: "earshot.sessions", qos: .utility)
    private var timer: Timer?
    private var busy = false

    private struct Seen {
        var size: Int
        var modified: Date
        var state: SessionTranscript.State
        var title: String
    }
    // Only touched on `work`.
    nonisolated(unsafe) private var seen: [String: Seen] = [:]
    nonisolated(unsafe) private var baselined = false

    init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")) {
        self.root = root
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    private func tick() {
        guard !busy else { return }
        busy = true
        let root = self.root
        work.async { [self] in
            let events = scan(root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.busy = false
                    if let newest = events.latest, newest.at > (self.latest?.at ?? .distantPast) { self.latest = newest }
                    events.resumed.forEach { self.onResumed?($0) }
                    events.finished.forEach { self.latest = $0; self.onFinished?($0) }
                }
            }
        }
    }

    private nonisolated func scan(_ root: URL) -> (finished: [Finished], resumed: [String], latest: Finished?) {
        let fm = FileManager.default
        var finished: [Finished] = []
        var resumed: [String] = []
        var latest: Finished?
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let cutoff = Date().addingTimeInterval(-12 * 3600)
        for listed in candidates(root, cutoff: cutoff) {
            // A fresh URL each time: a URL keeps the size and date it read first.
            let file = URL(fileURLWithPath: listed.path)
            let dir = file.deletingLastPathComponent()
            do {
                guard let v = try? file.resourceValues(forKeys: Set(keys)), let modified = v.contentModificationDate, let size = v.fileSize,
                      modified > cutoff else { continue }
                let path = file.path
                let old = seen[path]
                if let old, old.size == size, old.modified == modified { continue }
                // A file seen before only needs its newest part (the latest
                // turn); the full 400 KB only when that isn't enough.
                guard var tail = Self.tail(of: file, bytes: old == nil ? 400_000 : 48_000) else { continue }
                var parsed = SessionTranscript.parse(tail: tail.text, partial: tail.partial)
                // A turn that just finished: read further back too, to see who
                // started it (you, or the session's own background work).
                let newFinish: Bool = {
                    guard case .finished(let id, _) = parsed.state else { return false }
                    if case .finished(let oldID, _) = old?.state { return oldID != id }
                    return true
                }()
                if old != nil, newFinish || parsed.state == .unknown || parsed.state == .working && !tail.text.contains("\"type\":\"user\""),
                   let full = Self.tail(of: file, bytes: 400_000) {
                    tail = full
                    parsed = SessionTranscript.parse(tail: tail.text, partial: tail.partial)
                }
                let title = parsed.title ?? old?.title ?? dir.lastPathComponent
                var state = parsed.state
                if state == .unknown { state = old?.state ?? .unknown }
                seen[path] = Seen(size: size, modified: modified, state: state, title: title)
                let session = file.deletingPathExtension().lastPathComponent
                guard case .finished(let id, let text) = state else {
                    // Only your own new prompt makes the last reply old news.
                    if case .finished = old?.state, state == .working, !parsed.automatic { resumed.append(session) }
                    continue
                }
                // A turn the session started by itself (background work checking
                // in): not news, unless it ends by asking you something.
                if parsed.automatic, !Self.asksYou(text) {
                    if baselined, old.map({ if case .finished(let oldID, _) = $0.state { return oldID != id } else { return true } }) ?? true {
                        Log.write("sessions: \(Log.quote(title)) checked in on its own (background work); no card")
                    }
                    continue
                }
                let item = Finished(session: session, title: title, text: text, id: id, at: modified)
                if !baselined {
                    // What was already finished when Earshot started isn't news.
                    if modified > (latest?.at ?? .distantPast) { latest = item }
                    continue
                }
                if case .finished(let oldID, _) = old?.state, oldID == id { continue }
                finished.append(item)
            }
        }
        baselined = true
        return (finished.sorted { $0.at < $1.at }, resumed, latest)
    }

    // Only touched on `work`: each folder's listing, kept until the folder changes.
    nonisolated(unsafe) private var listings: [String: (modified: Date, files: [URL], at: Date)] = [:]

    /// Transcript files worth a look: a folder is listed again only when it
    /// changed (a new session) or every minute; of its files only those
    /// written in the last 12 hours count. (There are hundreds of old ones.)
    private nonisolated func candidates(_ root: URL, cutoff: Date) -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let l = listings[dir.path], l.modified == modified, Date().timeIntervalSince(l.at) < 60 {
                out += l.files
                continue
            }
            let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "jsonl" && ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > cutoff }
            listings[dir.path] = (modified, files, Date())
            out += files
        }
        return out
    }

    /// The reply ends by asking you something.
    nonisolated static func asksYou(_ text: String) -> Bool {
        let last = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? ""
        return last.trimmingCharacters(in: .whitespaces).hasSuffix("?")
    }

    private nonisolated static func tail(of file: URL, bytes: Int) -> (text: String, partial: Bool)? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd() else { return nil }
        let start = end > UInt64(bytes) ? end - UInt64(bytes) : 0
        try? h.seek(toOffset: start)
        guard let data = try? h.readToEnd() else { return nil }
        return (String(decoding: data, as: UTF8.self), start > 0)
    }
}

/// Finished replies waiting to be heard. Nothing here speaks by itself: you
/// play the queue with its shortcut or from the menu, oldest first; pressing
/// again while it plays skips to the next one.
@MainActor
final class ListeningQueue: ObservableObject {
    struct Item: Codable, Identifiable, Equatable {
        var id: String
        var session: String
        var title: String
        var text: String
        var at: Date
        var heard = false
    }

    @Published private(set) var items: [Item] = []
    var waiting: [Item] { items.filter { !$0.heard } }

    private let reader: Reader
    private let persist: Bool
    private var playing: String?

    init(reader: Reader, persist: Bool) {
        self.reader = reader
        self.persist = persist
        if persist, let data = UserDefaults.standard.data(forKey: "listeningQueue"),
           let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved.filter { $0.at > Date().addingTimeInterval(-86400) }
        }
    }

    private func save() {
        if items.count > 30 { items.removeFirst(items.count - 30) }
        guard persist, let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: "listeningQueue")
    }

    /// Only a session's latest reply is kept.
    func add(_ f: SessionWatcher.Finished) {
        // Replies left unheard for a day are stale: "26 waiting" helps no one.
        let before = items.count
        items.removeAll { $0.session == f.session || $0.at < Date().addingTimeInterval(-86400) }
        if before - items.count > 1 { Log.write("queue: let go of \(before - items.count - 1) replies older than a day") }
        items.append(Item(id: f.id, session: f.session, title: f.title, text: f.text, at: f.at))
        save()
        Log.write("queue: added \(Log.quote(f.title, 50)) (\(f.text.count) chars); \(waiting.count) waiting")
    }

    func remove(session: String) {
        guard items.contains(where: { $0.session == session && !$0.heard }) else { return }
        if playing != nil, items.first(where: { $0.id == playing })?.session == session { return }  // you're listening to it
        items.removeAll { $0.session == session }
        save()
        Log.write("queue: dropped a reply whose session moved on; \(waiting.count) waiting")
    }

    func clear() {
        items.removeAll()
        save()
    }

    private func markHeard(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].heard = true
        save()
    }

    /// You read something yourself: a queued reply with the same text is heard.
    func noteUserRead(_ text: String) {
        func norm(_ t: String) -> String { String(t.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        let read = norm(text)
        for item in waiting {
            let probe = String(norm(SessionTranscript.speakable(item.text)).prefix(60))
            if probe.count >= 20, read.contains(probe) { markHeard(item.id) }
        }
    }

    /// Plays the oldest waiting reply; while one is playing, skips to the next.
    func playOrSkip() {
        if let id = playing, reader.isActive {
            markHeard(id)
            playing = nil
            reader.stop()
        }
        guard let next = waiting.first else {
            reader.flash(items.isEmpty ? "Nothing in the listening queue" : "Listening queue finished")
            return
        }
        play(next)
    }

    func play(_ item: Item) {
        let left = waiting.filter { $0.id != item.id }.count
        let name = SessionTranscript.shortName(item.title, words: 6)
        let started = reader.read("\(name).\n" + SessionTranscript.speakable(item.text), source: "queue", onFinish: { [weak self] in
            guard let self else { return }
            self.markHeard(item.id)
            self.playing = nil
            // On to the next one, like a playlist.
            if let next = self.waiting.first { self.play(next) }
        }, onInterrupt: { [weak self] in
            if self?.playing == item.id { self?.playing = nil }
        })
        if started {
            playing = item.id
            Log.write("queue: playing \(Log.quote(item.title, 50)), \(left) more waiting")
        }
    }
}
