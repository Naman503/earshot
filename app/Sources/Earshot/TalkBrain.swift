import EarshotCore
import Foundation

/// Claude for a voice conversation: one `claude` process kept warm for the whole call,
/// on the user's own plan. It has no tools and saves nothing.
@MainActor
final class TalkBrain {
    enum Event { case text(String), ended, failed(String), paidUsage }
    var onEvent: ((Event) -> Void)?

    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    /// Goes up with every process, so nothing late from an earlier one counts.
    private var life = 0
    private var writing = false, dropping = false
    /// Said, not sent yet.
    private var next: String?
    /// It's certain that the user's plan pays; until then nothing is sent.
    private var onPlan = false
    private var interrupts = 0
    private var named = false
    private var lastStart = Date.distantPast

    static var available: Bool { ReplySummarizer.claudePath != nil }

    @discardableResult
    func start() -> Bool {
        stop()
        guard let path = ReplySummarizer.claudePath else { return false }
        // A folder of its own, empty: no project's settings or files.
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Earshot/talk")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = TalkWire.arguments()
        p.currentDirectoryURL = folder
        p.environment = TalkWire.environment(ProcessInfo.processInfo.environment, claude: path)
        p.qualityOfService = .userInitiated
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        // Writing to a process that just ended must not end Earshot.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        life += 1
        let mine = life
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.life == mine { self?.receive(data) } } }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.life == mine { self?.exited(code) } } }
        }
        do { try p.run() } catch {
            Log.write("talk: couldn't start claude: \(error.localizedDescription)")
            return false
        }
        process = p
        input = inPipe.fileHandleForWriting
        lastStart = Date()
        write(TalkWire.hello)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.life == mine, !self.onPlan else { return }
            Log.write("talk: claude didn't say which account it uses")
            self.refuse()
        }
        Log.write("talk: claude started, pid \(p.processIdentifier)")
        return true
    }

    func stop() {
        life += 1
        // It leaves by itself once its input closes; make sure of it.
        try? input?.close()
        if let p = process, p.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
        }
        process = nil
        input = nil
        buffer = Data()
        writing = false
        dropping = false
        next = nil
        named = false
        onPlan = false
    }

    private func refuse() {
        kill()
        onEvent?(.paidUsage)
    }

    /// At once: Earshot is quitting, or it would cost money.
    func kill() {
        process?.terminate()
        stop()
    }

    #if TEST_COMMANDS
    func testKill() { process?.terminate() }
    #endif

    func say(_ text: String) {
        // A reply is still being stopped: this goes right after it.
        if writing || !onPlan {
            next = next.map { $0 + "\n" + text } ?? text
            interrupt()
            return
        }
        writing = true
        write(TalkWire.user(text))
    }

    /// Only quiet was asked for: what's still waiting to be sent isn't wanted either.
    func forget() { next = nil }

    /// Stops the reply being written.
    func interrupt() {
        guard writing, !dropping else { return }
        dropping = true
        interrupts += 1
        let mine = life, n = interrupts
        write(TalkWire.interrupt("i\(n)"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.life == mine, self.dropping, self.interrupts == n else { return }
            Log.write("talk: claude didn't stop when asked; starting it again")
            self.restart()
        }
    }

    /// A new process: what was said earlier in the call is gone.
    private func restart() {
        let waiting = next
        process?.terminate()
        guard start() else { onEvent?(.failed("Claude couldn't be started")); return }
        if let waiting { say(waiting) }
    }

    private func write(_ data: Data) {
        do { try input?.write(contentsOf: data) } catch { Log.write("talk: claude isn't taking anything (\(error.localizedDescription))") }
    }

    private func exited(_ code: Int32) {
        Log.write("talk: claude exited (\(code))")
        guard Date().timeIntervalSince(lastStart) > 20 else { stop(); onEvent?(.failed("Claude stopped working")); return }
        let lost = writing && !dropping
        restart()
        if lost { onEvent?(.failed("")) }
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        let mine = life
        while life == mine, let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer = Data(buffer[buffer.index(after: nl)...])
            switch TalkWire.event(line) {
            case .started(let model, let key):
                if key != "none" {
                    Log.write("talk: claude would use an API key (\(key)), not the plan")
                    refuse()
                } else if !named { named = true; Log.write("talk: \(model)") }
            case .account(let plan):
                guard plan else {
                    Log.write("talk: claude isn't signed in with a plan")
                    refuse()
                    return
                }
                onPlan = true
                if let text = next { next = nil; say(text) }
            case .text(let t):
                if writing, !dropping { onEvent?(.text(t)) }
            case .ended(let error):
                let dropped = dropping
                writing = false
                dropping = false
                if let text = next { next = nil; say(text) }
                if dropped { continue }
                if let error {
                    Log.write("talk: claude error: \(Log.quote(error, 120))")
                    onEvent?(.failed(error))
                } else { onEvent?(.ended) }
            case .paidUsage:
                Log.write("talk: past the plan's limits")
                refuse()
            case .other: break
            }
        }
    }
}
