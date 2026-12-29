import AVFoundation
import EarshotCore

/// Speaks a conversation's sentences as they arrive, in Earshot's own voice and at your
/// speed. Holds the output open for the whole call, so no reply waits for the earbuds.
@MainActor
final class TalkVoice {
    /// A sentence was heard to its end.
    var onPlayed: ((String) -> Void)?
    /// Everything given so far was heard.
    var onEmpty: (() -> Void)?
    /// The first sound of a reply is on its way out.
    var onSound: (() -> Void)?
    /// Another output, which the microphone may or may not hear.
    var onRoute: (() -> Void)?
    /// No allowed output any more.
    var onLost: (() -> Void)?

    private final class Item {
        let text: String
        var audio: AVAudioPCMBuffer?
        var made = false, queued = false
        init(_ text: String) { self.text = text }
    }
    private let reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings
    private let apple = AppleEngine()
    private var items: [Item] = []
    /// Goes up when what's queued is dropped.
    private var round = 0
    /// Something given since it was last quiet couldn't be made into sound.
    private(set) var missedSome = false
    private var open = false, held = false, sounded = false, active = false
    private var usual: (route: (() -> Void)?, reset: (() -> Void)?)
    private var device: OutputDevice?

    init(reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings) {
        self.reader = reader
        self.audio = audio
        self.kokoro = kokoro
        self.settings = settings
    }

    var isSpeaking: Bool { !items.isEmpty }
    var isHeld: Bool { held }
    /// The microphone can't hear it (earbuds, headphones).
    var isPrivate: Bool { device?.isHeadphones ?? false }

    /// Takes the output over from the reader (which has stopped).
    func begin() -> Bool {
        guard let d = audio.target(settings: settings) else { return false }
        active = true
        usual = (audio.onRouteChange, audio.onEngineReset)
        audio.onRouteChange = { [weak self] in self?.routeChanged() }
        audio.onEngineReset = { [weak self] in self?.openOutput() }
        device = d
        openOutput()
        return true
    }

    func end() {
        guard active else { return }
        drop()
        active = false
        open = false
        audio.onRouteChange = usual.route
        audio.onEngineReset = usual.reset
    }

    private func routeChanged() {
        guard active else { return }
        guard let d = audio.target(settings: settings) else { onLost?(); return }
        guard d.id != device?.id else { return }
        device = d
        openOutput()
        onRoute?()
    }

    private func openOutput() {
        guard active, let device else { return }
        open = false
        audio.prepareAsync(device: device) { [weak self] error in
            guard let self, self.active, self.device?.id == device.id else { return }
            if let error {
                Log.write("talk: the output didn't open (\(error.localizedDescription))")
                self.onLost?()
                return
            }
            self.open = true
            if !self.audio.player.isEmpty, !self.held { self.audio.playSafely() }
            self.queueReady()
        }
    }

    func speak(_ raw: String) {
        let text = TextPrep.apply(settings.pronunciations, to: TextPrep.clean(raw, options: settings.textOptions))
        let item = Item(raw), mine = round
        if items.isEmpty { missedSome = false }
        items.append(item)
        let speed = reader.speed, useKokoro = settings.engine == .kokoro && kokoro.status == .ready
        Task {
            let made = useKokoro ? await kokoro.synthesize(text, voice: reader.voice(for: text), pace: Pace(speed)).result.value
                : await apple.synthesize(text, voiceID: settings.appleVoiceID, speed: 1)
            guard mine == round else { return }
            audio.apply(speedStretch: useKokoro ? 1 : speed, volume: reader.testMuted ? 0 : settings.volume)
            // A piece cut at a comma goes straight on in the next.
            let ends = text.last.map { ".!?…".contains($0) } ?? true
            item.audio = made.flatMap { audio.buffer(for: $0, tail: ends ? 0.14 : 0.04)?.buffer }
            item.made = true
            if item.audio == nil { missedSome = true; Log.write("talk: a sentence made no sound") }
            queueReady()
        }
    }

    /// Queues what's been made, in order.
    private func queueReady() {
        guard open else { return }
        let mine = round
        for item in items {
            guard item.made else { break }
            guard !item.queued else { continue }
            item.queued = true
            guard let buffer = item.audio else { finished(item, mine); continue }
            if !sounded {
                sounded = true
                onSound?()
                let quiet = VoicePace.quietFirst(open: Date().timeIntervalSince(audio.openedAt), lead: AudioOutput.leadIn(buffer),
                                                 rate: audio.stretch.bypass ? 1 : Double(audio.stretch.rate))
                audio.player.scheduleSilence(frames: Int(quiet * audio.format.sampleRate))
            }
            audio.player.schedule(buffer) { [weak self] in self?.finished(item, mine) }
            if !held { audio.playSafely() }
        }
    }

    private func finished(_ item: Item, _ mine: Int) {
        guard mine == round else { return }
        items.removeAll { $0 === item }
        onPlayed?(item.text)
        guard mine == round, items.isEmpty else { return }
        sounded = false
        onEmpty?()
    }

    func hold() {
        held = true
        audio.player.pause()
    }

    func resume() {
        held = false
        if open, !audio.player.isEmpty { audio.playSafely() }
    }

    func drop() {
        round += 1
        held = false
        sounded = false
        audio.player.stop()
        guard !items.isEmpty else { return }
        items = []
        kokoro.cancelPending()
    }
}
