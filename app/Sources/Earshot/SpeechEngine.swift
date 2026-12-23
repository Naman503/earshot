import AVFoundation
import EarshotCore
import Foundation

/// Mono float32 audio for one chunk of text.
struct SpeechAudio {
    var samples: [Float]
    var sampleRate: Double
    /// When each word is spoken (empty if the engine doesn't say).
    var words: [SpokenWord] = []
    /// The same speech at other speeds (for instant switches).
    var alternates: [Pace: SpeechAudio] = [:]
}

/// A word (or a short word plus the next one) and when it's spoken, in seconds
/// from the start of its chunk's audio. `range` is UTF-16 in the chunk text.
struct SpokenWord: Equatable {
    var range: NSRange
    var start: Double
    var end: Double

    /// Short words ("of", "a", "the") are shown together with the next word,
    /// so the highlight doesn't flicker over them.
    static func grouped(_ words: [SpokenWord]) -> [SpokenWord] {
        var out: [SpokenWord] = []
        var i = 0
        while i < words.count {
            var w = words[i]
            if w.range.length <= 3, i + 1 < words.count {
                let n = words[i + 1]
                w = SpokenWord(range: NSUnionRange(w.range, n.range), start: w.start, end: n.end)
                i += 1
            }
            out.append(w)
            i += 1
        }
        return out
    }

    /// No timings from the engine (Apple voice): spread the words over the
    /// audio by length, which is close enough to follow along.
    static func estimated(for text: String, duration: Double) -> [SpokenWord] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, r, _, _ in ranges.append(r) }
        let weight = ranges.reduce(0) { $0 + $1.length + 2 }
        guard weight > 0, duration > 0 else { return [] }
        var t = 0.0
        return ranges.map { r in
            let d = duration * Double(r.length + 2) / Double(weight)
            defer { t += d }
            return SpokenWord(range: r, start: t, end: t + d)
        }
    }
}

/// The resident Kokoro process (engine/server.py) driven over stdio. Requests
/// are answered in order; stale ones are dropped with `cancel(before:)`.
@MainActor
final class KokoroEngine: ObservableObject {
    enum Status: Equatable { case notInstalled, starting, ready, asleep, failed(String) }
    /// Woken from sleep and not ready yet: readings wait for it rather than
    /// switching to the Apple voice.
    private(set) var waking = false

    @Published private(set) var status: Status = .starting
    @Published private(set) var voices: [String] = []

    static var engineDir: URL {
        if let custom = UserDefaults.standard.string(forKey: "enginePath"), !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Earshot/engine")
    }

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<SpeechAudio?, Never>] = [:]
    private var restarts = 0
    private var floor = 0

    func start() {
        let dir = Self.engineDir
        let python = dir.appendingPathComponent(".venv/bin/python")
        let script = dir.appendingPathComponent("server.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else {
            status = .notInstalled
            Log.write("engine: not installed at \(dir.path)")
            return
        }
        status = .starting
        let p = Process()
        // Live, user-facing work: the voice keeps up while the Mac is busy.
        p.qualityOfService = .userInteractive
        p.executableURL = python
        p.arguments = [script.path]
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        // The voice model lives with the engine, not in ~/.cache: cache
        // cleaners emptied that, and every restart then failed with no voice.
        // Offline once it's there (no network checks); online until then, so a
        // missing model is fetched instead of failing.
        let hf = dir.appendingPathComponent("hf")
        env["HF_HOME"] = hf.path
        let model = hf.appendingPathComponent("hub/models--prince-canuma--Kokoro-82M/snapshots")
        if let snaps = try? FileManager.default.contentsOfDirectory(atPath: model.path), !snaps.isEmpty {
            env["HF_HUB_OFFLINE"] = "1"
        } else {
            env.removeValue(forKey: "HF_HUB_OFFLINE")
            Log.write("engine: voice model missing — downloading it (about 350 MB, once)")
        }
        env["TOKENIZERS_PARALLELISM"] = "false"
        // The main voice: with a Phonon voice the engine leaves Kokoro asleep
        // (it wakes for Hindi lines only), saving ~500 MB.
        env["EARSHOT_VOICE"] = UserDefaults.standard.string(forKey: "voice") ?? "af_heart"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            Task { @MainActor in self?.receive(data) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            guard let s = String(data: h.availableData, encoding: .utf8) else { return }
            // Known, harmless library chatter stays out of the log.
            let lines = s.split(separator: "\n").filter { line in
                !line.contains("words count mismatch") && !line.contains("torch.jit.script") && !line.contains("warnings.warn")
                    && !line.contains("Creating new KokoroPipeline") && !line.trimmingCharacters(in: .whitespaces).isEmpty
            }
            if !lines.isEmpty { Log.write("engine stderr: \(Log.error(lines.joined(separator: "\n")).suffix(400))") }
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in self?.terminated(code: proc.terminationStatus) }
        }
        do {
            try p.run()
            process = p
            stdin = inPipe.fileHandleForWriting
            Log.write("engine: started pid \(p.processIdentifier)")
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func stop() {
        try? stdin?.close()
        process?.terminate()
        process = nil
    }

    /// Frees the voice's memory (~0.8 GB) by stopping the engine; the next
    /// reading wakes it (a few seconds).
    func sleep() {
        guard status == .ready else { return }
        status = .asleep
        Log.write("engine: asleep (memory freed)")
        stop()
    }

    func wake() {
        guard status == .asleep else { return }
        waking = true
        Log.write("engine: waking")
        start()
    }

    private func terminated(code: Int32) {
        Log.write("engine: exited \(code)")
        process = nil
        for (_, c) in waiting { c.resume(returning: nil) }
        waiting.removeAll()
        guard status != .asleep else { return }  // stopped on purpose
        guard restarts < 3 else { status = .failed("Engine keeps crashing; see ~/Library/Logs/Earshot"); return }
        restarts += 1
        status = .starting
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start() }
    }

    /// Asks for audio; the returned id can be cancelled.
    func synthesize(_ text: String, voice: String, speed: Double = 1, pace: Pace = Pace(1),
                    also: [Pace] = [], keep: Bool = false) -> (id: Int, result: Task<SpeechAudio?, Never>) {
        // Made ahead during the double-tap wait: hand that over.
        if !keep, speed == 1, also.isEmpty, let p = prefetched.removeValue(forKey: Self.key(text, voice, pace)),
           Date().timeIntervalSince(p.at) < 5 {
            Log.write("engine: first piece was made during the tap wait")
            return (p.id, p.task)
        }
        let id = nextID
        nextID += 1
        if keep { kept.insert(id) }
        let task = Task { @MainActor [weak self] () -> SpeechAudio? in
            guard let self, self.status == .ready, keep || id >= self.floor else { return nil }
            let audio = await withCheckedContinuation { c in
                self.waiting[id] = c
                self.send(["op": "synth", "id": id, "text": text, "voice": voice, "speed": speed, "stretch": [pace.from, pace.to],
                           "also": also.map { [$0.from, $0.to] }, "keep": keep])
            }
            self.kept.remove(id)
            return audio
        }
        return (id, task)
    }

    /// Pieces asked for before a reading starts (during the wait to see if a
    /// tap is a double tap). Starting a reading cancels pending requests;
    /// these are kept, and `synthesize` hands one over when it matches.
    private var prefetched: [String: (id: Int, at: Date, task: Task<SpeechAudio?, Never>)] = [:]
    private var kept: Set<Int> = []
    private static func key(_ text: String, _ voice: String, _ pace: Pace) -> String {
        "\(voice)|\(String(format: "%.3f-%.3f", pace.from, pace.to))|\(text)"
    }

    func prefetch(_ text: String, voice: String, pace: Pace) {
        prefetched = prefetched.filter { Date().timeIntervalSince($0.value.at) < 5 }
        let key = Self.key(text, voice, pace)
        guard status == .ready, prefetched[key] == nil else { return }
        let r = synthesize(text, voice: voice, pace: pace, keep: true)
        prefetched[key] = (r.id, Date(), r.result)
    }

    /// A reading is about to start: have the engine bring the voice into RAM
    /// now (it may have been pushed to disk), while the text is being grabbed.
    func warm(voice: String) {
        if status == .asleep { wake(); return }
        guard status == .ready else { return }
        send(["op": "warm", "voice": voice])
    }

    /// Drops every queued request older than `id` and resolves them as nil.
    func cancel(before id: Int) {
        floor = max(floor, id)
        send(["op": "cancel_before", "id": id])
        for key in waiting.keys where key < id && !kept.contains(key) {
            waiting.removeValue(forKey: key)?.resume(returning: nil)
        }
    }


    /// Abandons every request made so far.
    func cancelPending() { cancel(before: nextID) }

    private func send(_ msg: [String: Any]) {
        guard let stdin, let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        try? stdin.write(contentsOf: data + Data([0x0A]))
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let headerData = buffer[buffer.startIndex..<nl]
            guard let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
                buffer.removeSubrange(buffer.startIndex...nl)
                continue
            }
            let size = header["bytes"] as? Int ?? 0
            let bodyStart = buffer.index(after: nl)
            guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= size else { return }  // wait for the body
            let body = buffer[bodyStart..<buffer.index(bodyStart, offsetBy: size)]
            handle(header, body: Data(body))
            buffer = Data(buffer[buffer.index(bodyStart, offsetBy: size)...])
        }
    }

    private func handle(_ h: [String: Any], body: Data) {
        switch h["type"] as? String {
        case "ready":
            status = .ready
            waking = false
            restarts = 0
            send(["op": "voices"])
            Log.write("engine: ready")
        case "voices":
            voices = h["voices"] as? [String] ?? []
        case "audio":
            guard let id = h["id"] as? Int, let c = waiting.removeValue(forKey: id) else { return }
            let rate = h["sr"] as? Double ?? 24000
            func words(_ raw: Any?) -> [SpokenWord] {
                (raw as? [[Double]] ?? []).compactMap { w in
                    w.count == 4 ? SpokenWord(range: NSRange(location: Int(w[0]), length: Int(w[1])), start: w[2], end: w[3]) : nil
                }
            }
            // One part per speed, their audio back to back in the body.
            var parts: [(Pace, SpeechAudio)] = []
            var offset = 0
            for p in h["parts"] as? [[String: Any]] ?? [] {
                let n = p["bytes"] as? Int ?? 0
                guard offset + n <= body.count else { break }
                let samples = body.subdata(in: offset..<offset + n).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let speeds = p["stretch"] as? [Double] ?? []
                parts.append((Pace(from: speeds.first ?? 1, to: speeds.last ?? 1), SpeechAudio(samples: samples, sampleRate: rate, words: words(p["words"]))))
                offset += n
            }
            guard var main = parts.first?.1 else {
                let samples = body.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                c.resume(returning: SpeechAudio(samples: samples, sampleRate: rate, words: words(h["words"])))
                return
            }
            for (pace, audio) in parts.dropFirst() { main.alternates[pace] = audio }
            c.resume(returning: main)
        case "error":
            Log.write("engine error: \(Log.error(h["message"] as? String ?? ""))")
            if let id = h["id"] as? Int {
                waiting.removeValue(forKey: id)?.resume(returning: nil)
            }
        default:
            break
        }
    }
}

/// Apple's built-in voices rendered to buffers, used as a fallback while Kokoro
/// starts or when chosen in Settings.
@MainActor
final class AppleEngine {
    private let synth = AVSpeechSynthesizer()

    static var englishVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
    }

    func synthesize(_ text: String, voiceID: String, speed: Double) async -> SpeechAudio? {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(identifier: voiceID) ?? Self.englishVoices.first
        // Speed is applied by the player's time-stretch, so render at normal rate.
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        return await withCheckedContinuation { c in
            var samples: [Float] = []
            var rate = 22050.0
            var done = false
            synth.write(utterance) { buffer in
                guard !done else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    done = true
                    c.resume(returning: SpeechAudio(samples: samples, sampleRate: rate))
                    return
                }
                rate = pcm.format.sampleRate
                if let f = pcm.floatChannelData {
                    samples.append(contentsOf: UnsafeBufferPointer(start: f[0], count: Int(pcm.frameLength)))
                } else if let i = pcm.int16ChannelData {
                    samples.append(contentsOf: UnsafeBufferPointer(start: i[0], count: Int(pcm.frameLength)).map { Float($0) / 32768 })
                }
            }
        }
    }
}
