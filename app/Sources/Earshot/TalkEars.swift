import AVFoundation
import EarshotCore
import Speech

enum TalkHeard {
    case sound, partial(String), final(String, TalkTiming)
    /// There was sound, but the recogniser took too long over it.
    case missed
    case failed(String)
}

/// For the log: when the last sound was, the quiet after it, and how long the words then took.
struct TalkTiming { var lastSound: Date; var pause: TimeInterval; var wrote: TimeInterval }

/// (`TalkEars`, which older macOS doesn't have the recogniser for.)
protocol TalkHearing: AnyObject {
    var onEvent: ((TalkHeard) -> Void)? { get set }
    func take(_ samples: [Int16])
    func setDeaf(_ on: Bool)
    /// Once the recogniser is loaded; the first time on a busy Mac takes seconds.
    func warmUp() async
    /// No more sound comes: what was being said ends here, and is still written down.
    func finish()
    func close()
}

/// Hears turns: finds where speech starts and ends, and has macOS's own on-device
/// recogniser write it down. Nothing leaves the Mac or is stored, there's no model to
/// download, and the recogniser gets no sound while nobody speaks.
@available(macOS 26, *)
final class TalkEars: TalkHearing, @unchecked Sendable {
    /// On the main thread.
    var onEvent: ((TalkHeard) -> Void)?

    /// Quiet that ends a turn.
    private static let pause: TimeInterval = 0.5
    /// Sound without (new) words for this long isn't someone talking to us.
    private static let noNewWords: TimeInterval = 3
    /// Kept from before the gate opened, so the first word is whole.
    private static let before = TalkMic.rate * 2 / 5
    private static let frame = Int(Double(TalkMic.rate) * SpeechGate.frame)

    private let queue = DispatchQueue(label: "earshot.talk.ears", qos: .userInitiated)
    private let locale: Locale
    // Queue only.
    private var gate = SpeechGate()
    private var rest: [Int16] = [], past: [Int16] = []
    private var turn: Turn?, spare: Turn?
    private var lastWords = Date(), lastSound = Date()
    private var closed = false, deaf = false

    /// The installed kind of English closest to the Mac's own, or nil when there's none.
    static func locale() async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        let have = await SpeechTranscriber.installedLocales
        func find(_ l: Locale) async -> Locale? {
            guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: l) else { return nil }
            return have.first { $0.identifier(.bcp47) == l.identifier(.bcp47) }
        }
        if Locale.current.language.languageCode == .english, let own = await find(.current) { return own }
        if let us = await find(Locale(identifier: "en_US")) { return us }
        return have.first { $0.language.languageCode == .english }
    }

    init(locale: Locale) {
        self.locale = locale
        queue.async { self.spare = Turn(locale) }
    }

    func warmUp() async {
        let first = await withCheckedContinuation { c in queue.async { c.resume(returning: self.spare) } }
        await first?.isReady()
    }

    func finish() { take([Int16](repeating: 0, count: Int(Double(TalkMic.rate) * (Self.pause + 0.4)))) }

    func close() {
        queue.async { [self] in
            closed = true
            turn?.cancel(); spare?.cancel()
            turn = nil; spare = nil
        }
    }

    /// While the voice plays where the microphone hears it, listening would only hear that.
    func setDeaf(_ on: Bool) {
        queue.async { [self] in
            guard deaf != on else { return }
            deaf = on
            past = []; rest = []
            guard on, let t = turn else { return }
            turn = nil
            gate.close()
            t.cancel()
            send(.final("", TalkTiming(lastSound: lastSound, pause: 0, wrote: 0)))
        }
    }

    func take(_ samples: [Int16]) {
        queue.async { [self] in
            guard !closed, !deaf else { return }
            rest += samples
            while rest.count >= Self.frame {
                hear(Array(rest.prefix(Self.frame)))
                rest.removeFirst(Self.frame)
            }
        }
    }

    private func send(_ e: TalkHeard) { DispatchQueue.main.async { self.onEvent?(e) } }

    private func hear(_ frame: [Int16]) {
        if gate.feed(SpeechGate.level(frame)) {
            let t = spare ?? Turn(locale)
            spare = nil
            turn = t
            lastWords = Date()
            t.onPartial = { [weak self, weak t] text in
                guard let self else { return }
                self.queue.async {
                    guard let t, self.turn === t else { return }
                    self.lastWords = Date()
                    self.send(.partial(text))
                }
            }
            send(.sound)
            t.feed(past)
            past = []
        }
        guard let t = turn else {
            past += frame
            if past.count > Self.before { past.removeFirst(past.count - Self.before) }
            return
        }
        t.feed(frame)
        if gate.quiet == 0 { lastSound = Date() }
        guard gate.quiet >= Self.pause || Date().timeIntervalSince(lastWords) > Self.noNewWords else { return }
        turn = nil
        let quiet = gate.quiet, sound = lastSound, over = Date()
        gate.close()
        t.finish { [weak self] text, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if self.spare == nil { self.spare = Turn(self.locale) }
                if error == Turn.tooLong {
                    Log.write("talk: the recogniser took too long")
                    self.send(.missed)
                }
                else if let error { self.send(.failed(error)) }
                else { self.send(.final(text, TalkTiming(lastSound: sound, pause: quiet, wrote: Date().timeIntervalSince(over)))) }
            }
        }
    }
}

/// The recogniser for one turn. A fresh one each time: one kept going lost the first
/// words of the next turn. It takes sound at once, before it's ready.
@available(macOS 26, *)
private final class Turn: @unchecked Sendable {
    static let tooLong = "too long"
    /// Under `lock`: set on one queue, called on another.
    private var partial: ((String) -> Void)?
    var onPartial: ((String) -> Void)? {
        get { lock.withLock { partial } }
        set { lock.withLock { partial = newValue } }
    }
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let analyzer: SpeechAnalyzer
    private let lock = NSLock()
    private var done = "", latest = "", failure: String?
    private var ready: Task<Void, Never>!, results: Task<Void, Never>!
    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(TalkMic.rate), channels: 1, interleaved: true)!

    init(_ locale: Locale) {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        self.input = input
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .lingering))
        self.analyzer = analyzer
        ready = Task { [weak self] in
            do {
                guard await transcriber.availableCompatibleAudioFormats.contains(where: {
                    $0.commonFormat == .pcmFormatInt16 && $0.sampleRate == Double(TalkMic.rate) && $0.channelCount == 1
                }) else { self?.fail("the recogniser takes another kind of sound"); return }
                try await analyzer.prepareToAnalyze(in: Self.format)
                try await analyzer.start(inputSequence: stream)
            } catch { self?.fail(error.localizedDescription) }
        }
        results = Task { [weak self] in
            do {
                for try await r in transcriber.results { self?.got(String(r.text.characters), final: r.isFinal) }
            } catch { if !(error is CancellationError) { self?.fail(error.localizedDescription) } }
        }
    }

    func isReady() async { await ready.value }

    private func fail(_ why: String) { lock.withLock { failure = failure ?? why } }

    private func got(_ text: String, final: Bool) {
        let all = lock.withLock {
            if final { done += text; latest = "" } else { latest = text }
            return done + latest
        }
        if all.contains(where: \.isLetter) { onPartial?(all) }
    }

    func feed(_ samples: [Int16]) {
        guard !samples.isEmpty, let b = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { b.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        input.yield(AnalyzerInput(buffer: b))
    }

    /// The turn is over: its words, or what's wrong.
    func finish(_ then: @escaping (String, String?) -> Void) {
        input.finish()
        let once = NSLock()
        nonisolated(unsafe) var told = false
        let tell = { [self] in
            guard once.withLock({ let first = !told; told = true; return first }) else { return }
            let (text, failure) = lock.withLock { (done + latest, failure) }
            then(text.trimmingCharacters(in: .whitespacesAndNewlines), text.isEmpty ? failure : nil)
            cancel()
        }
        Task {
            await ready.value
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                await results.value
            } catch { fail(error.localizedDescription) }
            tell()
        }
        // Never leave someone waiting for an answer: what's there by then will do.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
            fail(Self.tooLong)
            tell()
        }
    }

    func cancel() {
        onPartial = nil
        input.finish()
        ready.cancel()
        results.cancel()
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }
}
