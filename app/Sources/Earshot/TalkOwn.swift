import EarshotCore
import Foundation

/// The Claude sessions a voice conversation opened: ordinary ones in the user's projects,
/// kept like any other. They go on after the conversation ends, until they're done; what
/// they need or found meanwhile waits for the next one, never spoken by itself.
@MainActor
final class TalkOwn {
    struct Session { let id: String, name: String, folder: String }
    enum Event { case step(Session, String), asks(Session, TalkAsk), withdrawn(String), finished(Session, words: String, reply: String), failed(Session, String), paidUsage(Session) }
    var onEvent: ((Event) -> Void)?

    private final class Running {
        let session: Session, claude: ClaudeProcess
        /// Given and not answered yet.
        var words: [String] = [], isBusy = false
        /// Given while it was busy with others: for its next turn, or taken into this one.
        var late: [String] = []
        var isWorking: Bool { isBusy || !words.isEmpty || !late.isEmpty }
        var lastSign = Date(), asked: Set<String> = []
        init(_ s: Session, _ c: ClaudeProcess) { session = s; claude = c }
    }
    private var running: [String: Running] = [:]
    private var timer: Timer?
    /// A conversation is on: those that are done stay ready for more.
    var isTalking = false { didSet { if !isTalking { rest() } } }
    private var known: [TalkSessions.Own]
    let file: URL
    static let most = 4
    /// Without a sign of life for this long it's given up.
    private static let longestSilence: TimeInterval = 1800

    init(file: URL) {
        self.file = file
        known = TalkSessions.own(file)
    }

    var working: [Session] { running.values.filter(\.isWorking).sorted { $0.lastSign > $1.lastSign }.map(\.session) }
    func isWorking(_ id: String) -> Bool { running[id]?.isWorking ?? false }

    /// A new session in `folder` that starts with `words`. nil: it couldn't be started.
    func open(_ words: String, name: String, folder: String) -> Session? {
        let s = Session(id: UUID().uuidString.lowercased(), name: name, folder: folder)
        guard start(s, again: false) else { return nil }
        known.append(.init(id: s.id, name: name, folder: folder, when: Date()))
        keep()
        give(words, s.id)
        Log.write("talk own: \(s.id) opened in \(Log.quote(folder))")
        return s
    }

    /// The user's next words to one of them.
    func tell(_ words: String, id: String) -> Bool {
        guard let o = known.first(where: { $0.id == id }) else { return false }
        if running[id] == nil, !start(Session(id: id, name: o.name, folder: o.folder), again: true) { return false }
        give(words, id)
        return true
    }

    func allow(_ ask: TalkAsk, _ id: String, answers: [String: String] = [:]) { answer(ask, id, TalkWire.allow(ask, answers: answers)) }
    func deny(_ ask: TalkAsk, _ id: String, _ why: String) { answer(ask, id, TalkWire.deny(ask, why)) }

    private func answer(_ ask: TalkAsk, _ id: String, _ line: Data) {
        guard let r = running[id], r.asked.remove(ask.id) != nil else { return }
        r.lastSign = Date()
        r.claude.write(line)
    }

    /// nil: all of them.
    @discardableResult
    func stop(_ id: String? = nil) -> [Session] {
        let gone = running.values.filter { (id == nil || $0.session.id == id) }
        for r in gone { r.claude.stop(now: true); running[r.session.id] = nil }
        return gone.filter(\.isWorking).map(\.session)
    }

    /// Lets go of one so the Claude app can take it over; `then` once its process is really gone.
    /// false: it's in the middle of something.
    func release(_ id: String, then: @escaping @MainActor () -> Void) -> Bool {
        if let r = running[id] {
            guard !r.isWorking else { return false }
            stopped(r)
        }
        whenGone(id, then)
        return true
    }

    /// Stopped, and maybe not gone yet.
    private var leaving: [(id: String, claude: ClaudeProcess)] = []

    private func stopped(_ r: Running) {
        r.claude.stop()
        running[r.session.id] = nil
        leaving = leaving.filter(\.claude.isRunning) + [(r.session.id, r.claude)]
    }

    private func whenGone(_ id: String, _ then: @escaping @MainActor () -> Void) {
        guard leaving.contains(where: { $0.id == id && $0.claude.isRunning }) else { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.whenGone(id, then) }
    }

    /// The conversation is over: those with nothing to do go; a later one picks them up again.
    private func rest() {
        for r in running.values where !r.isWorking { stopped(r) }
    }

    /// Now and then.
    private func check() {
        if running.isEmpty { timer?.invalidate(); timer = nil }
        for r in running.values where r.isWorking && r.asked.isEmpty && Date().timeIntervalSince(r.lastSign) > Self.longestSilence {
            stop(r.session.id)
            onEvent?(.failed(r.session, "nothing came from it for half an hour"))
        }
    }

    private func give(_ words: String, _ id: String) {
        guard let r = running[id] else { return }
        if r.isBusy { r.late.append(words) } else { r.words.append(words) }
        r.lastSign = Date()
        if r.claude.onPlan { r.claude.write(TalkWire.user(words)) }
        if let i = known.firstIndex(where: { $0.id == id }) { known[i].when = Date(); keep() }
    }

    private func start(_ s: Session, again: Bool) -> Bool {
        guard let c = ClaudeProcess("talk own", TalkWire.session(id: s.id, name: s.name, again: again), quality: .utility, folder: s.folder) else { return false }
        let r = Running(s, c)
        running[s.id] = r
        if timer == nil {
            let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        c.onEvent = { [weak self, weak r] e in
            guard let self, let r, self.running[s.id] === r else { return }
            r.lastSign = Date()
            switch e {
            case .account: r.words.forEach { r.claude.write(TalkWire.user($0)) }
            case .started: r.isBusy = true
            case .step(let what): self.onEvent?(.step(s, what))
            case .asks(let ask):
                r.asked.insert(ask.id)
                self.onEvent?(.asks(s, ask))
            case .withdrawn(let id):
                r.asked.remove(id)
                self.onEvent?(.withdrawn(id))
            case .ended(let error, let reply):
                // Words said while it worked are answered together with the ones before, or after them.
                let words = r.words.joined(separator: " ")
                r.words = r.late
                r.late = []
                r.isBusy = false
                if !r.words.isEmpty {
                    // No next turn: they were taken into this one.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak r] in
                        guard let self, let r, !r.isBusy else { return }
                        r.words = []
                        if !self.isTalking { self.rest() }
                    }
                }
                Log.write("talk own: \(s.id) \(error == nil ? "done" : "failed"), \(reply.count) chars")
                if let error { self.onEvent?(.failed(s, error)) } else { self.onEvent?(.finished(s, words: words, reply: reply)) }
                if !self.isTalking { self.rest() }
            default: break
            }
        }
        c.onExit = { [weak self, weak r] _ in
            guard let self, let r, self.running[s.id] === r else { return }
            self.running[s.id] = nil
            if r.isWorking { self.onEvent?(.failed(s, "it stopped working")) }
        }
        c.onUnpaid = { [weak self] in
            self?.running[s.id] = nil
            self?.onEvent?(.paidUsage(s))
        }
        return true
    }

    private func keep() {
        known = Array(known.sorted { $0.when > $1.when }.prefix(30))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(known).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { Log.write("talk own: couldn't keep the list: \(error.localizedDescription)") }
    }
}
