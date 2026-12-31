import EarshotCore
import Foundation

/// Claude for a voice conversation: one `claude` process kept warm for the whole call.
/// It saves nothing, and its only tools pass the user's words on (`TalkTools`).
@MainActor
final class TalkBrain {
    enum Event { case text(String), tool(String, about: String), ended, failed(String), paidUsage }
    var onEvent: ((Event) -> Void)?

    /// The user's other sessions, when it may send to them, and the projects new ones can be opened in.
    var place: TalkSessions.Place?, projects: [String] = []
    private var claude: ClaudeProcess?
    private var writing = false, dropping = false
    /// Said, not sent yet.
    private var next: String?
    private var interrupts = 0

    static var available: Bool { ReplySummarizer.claudePath != nil }

    @discardableResult
    func start() -> Bool {
        stop()
        let me = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard let c = ClaudeProcess("talk", TalkWire.arguments(executable: me, place: place, projects: projects), quality: .userInitiated) else { return false }
        claude = c
        c.onEvent = { [weak self] in self?.happened($0) }
        c.onExit = { [weak self] _ in self?.exited() }
        c.onUnpaid = { [weak self] in
            self?.stop()
            self?.onEvent?(.paidUsage)
        }
        return true
    }

    /// `now`: Earshot is quitting.
    func stop(now: Bool = false) {
        claude?.stop(now: now)
        claude = nil
        writing = false
        dropping = false
        next = nil
    }

    #if TEST_COMMANDS
    func testKill() { claude?.testKill() }
    #endif

    func say(_ text: String) {
        // A reply is still being stopped: this goes right after it.
        if writing || claude?.onPlan != true {
            next = next.map { $0 + "\n" + text } ?? text
            interrupt()
            return
        }
        writing = true
        claude?.write(TalkWire.user(text))
    }

    /// Only quiet was asked for: what's still waiting to be sent isn't wanted either.
    func forget() { next = nil }

    /// Stops the reply being written.
    func interrupt() {
        guard writing, !dropping else { return }
        dropping = true
        interrupts += 1
        let mine = claude, n = interrupts
        mine?.write(TalkWire.interrupt("i\(n)"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, let mine, self.claude === mine, self.dropping, self.interrupts == n else { return }
            Log.write("talk: claude didn't stop when asked; starting it again")
            self.restart()
        }
    }

    /// A new process: what was said earlier in the call is gone.
    private func restart() {
        let waiting = next
        claude?.stop(now: true)
        guard start() else { onEvent?(.failed("Claude couldn't be started")); return }
        if let waiting { say(waiting) }
    }

    private func exited() {
        guard let c = claude, Date().timeIntervalSince(c.started) > 20 else { stop(); onEvent?(.failed("Claude stopped working")); return }
        let lost = writing && !dropping
        restart()
        if lost { onEvent?(.failed("")) }
    }

    private func sendNext() {
        if let text = next { next = nil; say(text) }
    }

    private func happened(_ e: TalkWire.Event) {
        switch e {
        case .account: sendNext()
        case .text(let t): if writing, !dropping { onEvent?(.text(t)) }
        case .tool(let name, let about): if writing, !dropping { onEvent?(.tool(name, about: about)) }
        case .ended(let error, _):
            let dropped = dropping
            writing = false
            dropping = false
            sendNext()
            if dropped { return }
            if let error {
                Log.write("talk: claude error: \(Log.quote(error, 120))")
                onEvent?(.failed(error))
            } else { onEvent?(.ended) }
        case .started, .paidUsage, .step, .asks, .withdrawn, .other: break
        }
    }
}
