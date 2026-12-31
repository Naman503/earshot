import EarshotCore
import Foundation

/// One `claude -p` process that takes and gives JSON lines, on the user's own plan and
/// never an API key. Used once: a new one replaces it.
@MainActor
final class ClaudeProcess {
    var onEvent: ((TalkWire.Event) -> Void)?
    /// It ended by itself.
    var onExit: ((Int32) -> Void)?
    /// It would cost money, or it's unknown whether it does. It's gone already.
    var onUnpaid: (() -> Void)?
    /// It's certain that the plan pays; say nothing to it before.
    private(set) var onPlan = false
    let started = Date()

    private let process = Process(), name: String
    private let input: FileHandle
    /// Writing waits while `claude` doesn't read, so never on the main thread.
    private let writing = DispatchQueue(label: "earshot.claude.write", qos: .userInitiated)
    private var buffer = Data(), over = false, named = false

    /// A folder of its own, empty: no project's settings or files.
    private static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Earshot/talk")

    /// nil: it couldn't be started. `name` is for the log.
    init?(_ name: String, _ arguments: [String], quality: QualityOfService, folder: String? = nil) {
        self.name = name
        let inPipe = Pipe(), outPipe = Pipe()
        input = inPipe.fileHandleForWriting
        guard let path = ReplySummarizer.claudePath else { return nil }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = folder.map { URL(fileURLWithPath: $0) } ?? Self.folder
        process.environment = TalkWire.environment(ProcessInfo.processInfo.environment, claude: path)
        process.qualityOfService = quality
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        // Writing to a process that just ended must not end Earshot.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data) } }
        }
        process.terminationHandler = { [weak self] p in
            let code = p.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, !self.over else { return }
                Log.write("\(self.name): claude exited (\(code))")
                self.over = true
                self.onExit?(code)
            } }
        }
        do { try process.run() } catch {
            Log.write("\(name): couldn't start claude: \(error.localizedDescription)")
            return nil
        }
        write(TalkWire.hello)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, !self.over, !self.onPlan else { return }
            self.refuse("claude didn't say which account it uses")
        }
        Log.write("\(name): claude started, pid \(process.processIdentifier)")
    }

    func write(_ data: Data) {
        guard !over else { return }
        writing.async { [input, name] in
            do { try input.write(contentsOf: data) } catch { Log.write("\(name): claude isn't taking anything (\(error.localizedDescription))") }
        }
    }

    /// Nothing comes from it any more. It leaves by itself once its input closes; `now`: at once.
    /// Also for a while after `stop`.
    var isRunning: Bool { process.isRunning }

    func stop(now: Bool = false) {
        over = true
        writing.async { [input] in try? input.close() }
        let p = process
        guard p.isRunning else { return }
        if now { p.terminate(); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }

    #if TEST_COMMANDS
    func testKill() { process.terminate() }
    #endif

    private func refuse(_ why: String) {
        Log.write("\(name): \(why)")
        stop(now: true)
        onUnpaid?()
    }

    private func receive(_ data: Data) {
        guard !over else { return }
        buffer.append(data)
        while !over, let nl = buffer.firstIndex(of: 0x0A) {
            let event = TalkWire.event(Data(buffer[buffer.startIndex..<nl]))
            buffer = Data(buffer[buffer.index(after: nl)...])
            switch event {
            case .account(false): refuse("claude isn't signed in with a plan")
            case .started(_, let key) where key != "none": refuse("claude would use an API key (\(key)), not the plan")
            case .paidUsage: refuse("past the plan's limits")
            case .account: onPlan = true; onEvent?(event)
            case .started(let model, _):
                if !named { named = true; Log.write("\(name): \(model)") }
                onEvent?(event)
            default: onEvent?(event)
            }
        }
    }
}
