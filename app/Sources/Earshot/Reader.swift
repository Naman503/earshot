import AppKit
import AVFoundation
import EarshotCore
import Foundation

/// Reads text aloud: splits it into chunks, synthesizes a few ahead, plays them
/// back to back, and handles pause / skip / speed / headphone changes.
@MainActor
final class Reader: ObservableObject {
    enum State: Equatable { case idle, preparing, speaking, paused }

    @Published private(set) var state: State = .idle {
        didSet { holdPriority(state == .preparing || state == .speaking) }
    }
    /// While reading: no App Nap, and timers and audio work run on time.
    private var priorityActivity: NSObjectProtocol?

    private func holdPriority(_ on: Bool) {
        if on, priorityActivity == nil {
            priorityActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Reading aloud")
        } else if !on, let a = priorityActivity {
            ProcessInfo.processInfo.endActivity(a)
            priorityActivity = nil
        }
    }
    @Published private(set) var currentText = ""
    @Published private(set) var position = 0
    @Published private(set) var total = 0
    /// One-off status for the HUD ("Connect headphones…").
    @Published var notice: String?
    /// Recently read texts, newest first (for "Read again" and the menu).
    @Published private(set) var history: [String] = []
    var onStateChange: ((State) -> Void)?
    /// The word being spoken now, as a range in `currentText` (nil between words).
    @Published private(set) var spokenRange: NSRange?
    /// Called when the spoken word changes: its text and where to look for it.
    var onWord: ((String?, String, SpokenPlace?, WordLocator?) -> Void)?
    /// A reading that follows along on a page begins, at this sentence (well before its first word).
    var onFollow: ((WordLocator, Int) -> Void)?

    private let settings: Settings
    private let audio: AudioOutput
    private let kokoro: KokoroEngine
    private let apple = AppleEngine()
    private let media = MediaControl()
    let ducker = Ducker()

    private var chunks: [String] = []
    private var index = 0
    private var readID = 0
    private var playToken = 0
    private var cache: [Int: AVAudioPCMBuffer] = [:]
    private var failed = Set<Int>()
    private var requested = Set<Int>()
    private var scheduled: [Int] = []
    /// Speed baked into this reading's audio by the engine (WSOLA); the player
    /// only covers the difference after a speed change, until chunks regenerate.
    private var bakedSpeed = 1.0
    /// Speed each prepared chunk was generated at (Kokoro bakes the speed in).
    private var bakedFor: [Int: Pace] = [:]
    enum SpeedMode: CaseIterable { case normal, boost, slow }
    /// Boost (`settings.boostSpeed`) or slow (`settings.slowSpeed`) instead of the normal speed.
    @Published private(set) var speedMode: SpeedMode = .normal
    var boosted: Bool { speedMode == .boost }
    /// The speed in use right now.
    var speed: Double {
        switch speedMode {
        case .normal: settings.speed
        case .boost: settings.boostSpeed
        case .slow: settings.slowSpeed
        }
    }
    /// The speed you hear now: part-way up the climb in a long reading.
    var currentSpeed: Double { climbing?.speed(at: index) ?? speed }
    private var climbing: SpeedRamp? { isActive && usesKokoro && speedMode == .normal ? ramp : nil }
    /// This reading's climb, when it's long (nil: normal speed throughout).
    private var ramp: SpeedRamp? {
        didSet { rampEnds = climbEnds }
    }
    /// The settings `ramp` was made for, and the settings now.
    private var rampEnds = SpeedRamp.Ends(normal: 0, top: 0)
    private var climbEnds: SpeedRamp.Ends { .init(normal: settings.speed, top: settings.easeTo) }
    /// Goes up when the normal speed changes, so a sentence still being made
    /// at the old one isn't used.
    private var normalID = 0
    private var usesKokoro = false
    /// First chunk of a reading gets a short silent lead-in.
    private var leadInIndex: Int?
    private var deviceID: AudioDeviceID = 0
    private var pausedByRoute = false
    private var onFinish: (() -> Void)?
    /// Paragraph number of each chunk (for paragraph skips).
    private var paragraphOf: [Int] = []
    private var callTimer: Timer?
    private var checkingCall = false
    private var pausedForCall = false
    /// "Read anyway" during a call, for the next reading only.
    private var callOnce = false
    /// This reading was asked for during a call: don't pause it for the call,
    /// and never touch the call's audio (play/pause could mute a meeting).
    private var duringCall = false
    /// Asks before reading during a call; the closure reads anyway.
    var onInCall: ((@escaping () -> Void) -> Void)?
    /// Runs when this reading is cut short (Esc, a new tap, headphones gone).
    private var onInterrupt: (() -> Void)?
    /// Sentences made ahead of the voice. 4 normally; 8 for a while after the
    /// voice fell behind (the Mac is busy), so a slow spell doesn't leave a gap.
    private var lookahead = 4
    private var deepAheadUntil = Date.distantPast
    private var firstChunk = 0
    /// Each chunk made at every speed mode (normal / boost / slow), so a
    /// switch between them is an instant cut, not a wait for new audio.
    private struct Version { let buffer: AVAudioPCMBuffer; let words: [SpokenWord]; let timings: [SpokenWord] }
    private var versions: [Int: [SpeedMode: Version]] = [:]
    /// Which chunks are code / commands, read at the fast speed.
    private var technical: [Bool] = []
    /// Debug tests read silently and leave other audio alone without touching
    /// saved settings (a test that changed them and was cut short left Earshot
    /// at volume 0).
    var testMuted = false
    /// Test only: turn other audio down in a muted reading too.
    var testDucking = false
    /// Test only: a muted reading takes the media keys too.
    var testMediaKeys = false
    /// No allowed output (no headphones) for a reading the user asked for:
    /// offer "Read anyway". `retry` reads it again once speakers are allowed.
    var onNoOutput: ((_ retry: @escaping () -> Void) -> Void)?
    /// "Read anyway" was pressed: the next reading (only that one) may use
    /// the Mac's speakers. Every other reading needs headphones again.
    private var speakersOnce = false
    /// A reading you asked for, which earbud buttons may control (not a short
    /// announcement, and never during a call, where they belong to the call).
    private(set) var takesMediaKeys = false
    /// Listening stats for the Insights page.
    var insights: InsightsStore?
    /// When the current reading was asked for (to log how fast it started).
    private var readStartedAt: Date?
    /// When the untouched audio runs out after a speed change (for the log).
    private var switchAt: Date?
    /// Word timings per chunk, in seconds from the start of its buffer.
    private var timings: [Int: [SpokenWord]] = [:]
    /// Where each scheduled chunk starts in the player's timeline (frames since play).
    private var chunkFrames: [Int: (start: Int, length: Int)] = [:]
    private var scheduledFrames = 0
    /// What a speed change cut off the front of a chunk's text (UTF-16), so a
    /// word's place in the reading as it began is still known.
    private var cutOff: [Int: Int] = [:]
    /// How fast the voice is being made, to not start before it can keep going.
    private var voicePace = VoicePace()
    /// When the engine last delivered, and when each chunk was asked for.
    private var lastMade = Date.distantPast
    private var askedAt: [Int: Date] = [:]
    /// Since when the first piece (or the next, after running dry) is held back.
    private var heldSince: Date?
    private var wordTimer: Timer?
    private var spoken: (chunk: Int, word: Int)?
    /// Finds spoken words on the page this reading came from.
    private var locator: WordLocator?

    init(settings: Settings, audio: AudioOutput, kokoro: KokoroEngine) {
        self.settings = settings
        self.audio = audio
        self.kokoro = kokoro
        audio.onRouteChange = { [weak self] in self?.routeChanged() }
        audio.onEngineReset = { [weak self] in self?.engineReset() }
    }

    var isActive: Bool { state != .idle }

    // MARK: Start / stop

    /// Where a reading was when something interrupted it.
    struct Snapshot {
        var chunks: [String]
        var index: Int
        var paused: Bool
        var technical: [Bool] = []
        /// The page the reading came from, so the word highlight carries on after.
        var locator: WordLocator?
        var paragraphOf: [Int] = []
        var resumeKey: String?
        var takesMediaKeys = false
        var ramp: SpeedRamp?
        var rampEnds = SpeedRamp.Ends(normal: 0, top: 0)
    }

    // MARK: Carry on where a reading was stopped

    /// The text being read now, by its `ResumePlaces` key (nil for
    /// notifications, samples and auto-read, which aren't worth returning to).
    private var resumeKey: String?
    /// The reading that last carried on from a saved place: tapping it again
    /// right away means "no, from the top".
    private var lastResumed: (key: String, at: Date)?
    private lazy var resumePlaces: ResumePlaces = UserDefaults.standard.data(forKey: "resumePlaces")
        .flatMap { try? JSONDecoder().decode(ResumePlaces.self, from: $0) } ?? ResumePlaces()

    private func saveResumePlaces() {
        guard !testMuted else { return }  // tests never change what's saved
        UserDefaults.standard.set(try? JSONEncoder().encode(resumePlaces), forKey: "resumePlaces")
    }

    /// Called as a reading ends: remembers the sentence it stopped at, or
    /// forgets the text once it was read to the end.
    private func rememberPlace() {
        guard let key = resumeKey, !chunks.isEmpty else { return }
        resumeKey = nil
        let before = resumePlaces
        if index >= chunks.count - 1 { resumePlaces.forget(key) } else { resumePlaces.remember(key, index: index, total: chunks.count) }
        if resumePlaces != before { saveResumePlaces() }
    }

    /// An allowed output (headphones, by default) is connected right now.
    var canPlayNow: Bool { audio.target(settings: settings) != nil }

    /// Phonon makes a short piece in a few dozen ms: start with just the
    /// first few words. Kokoro keeps its longer first piece.
    private var firstPieceMax: Int { VoiceCatalog.isPhonon(testVoice ?? settings.voice) ? 32 : 60 }

    /// The climb for a reading of `parts` starting at `start`.
    private func easing(_ parts: [String], from start: Int) -> SpeedRamp? {
        let lengths = parts.map(\.count)
        guard settings.easeLongReadings, SpeedRamp.isLong(lengths, from: start, at: settings.speed) else { return nil }
        return SpeedRamp(lengths: lengths, from: start, low: settings.speed, high: settings.easeTo)
    }

    /// The normal speed or the top of the climb was changed (see `SpeedRamp.remade`).
    func speedSettingsChanged() {
        guard ramp != nil, isActive else { speedChanged(); return }
        if remakeClimb() { revoiceNormal() }
    }

    /// Brings the climb up to date with the settings; false when it already is
    /// (the speed keys do it themselves).
    private func remakeClimb() -> Bool {
        guard let ramp, rampEnds != climbEnds else { return false }
        self.ramp = ramp.remade(lengths: chunks.map(\.count), at: index, was: rampEnds, now: climbEnds)
        return true
    }

    /// What's made at the normal speed is out of date.
    private func revoiceNormal() {
        normalID += 1
        if speedMode == .normal {
            speedChanged(force: true)
        } else {
            // Going back to normal must not pick up the old audio.
            for i in versions.keys { versions[i]?[.normal] = nil }
        }
    }

    /// The speed chunk `i` should be spoken at in `mode`. Only the normal speed climbs:
    /// boost and slow are asked for by hand, so they apply as they are.
    /// Code and commands keep their own, faster speed.
    private func madeSpeed(_ i: Int, _ mode: SpeedMode) -> Double {
        let base: Double = switch mode {
        case .normal: ramp?.speed(at: i) ?? settings.speed
        case .boost: settings.boostSpeed
        case .slow: settings.slowSpeed
        }
        let isTechnical = chunks.count == technical.count && technical.indices.contains(i) && technical[i]
        return isTechnical ? max(base, settings.technicalSpeed) : base
    }

    /// How chunk `i` is spoken in `mode`: gliding from where the one before it ends.
    private func pace(_ i: Int, _ mode: SpeedMode) -> Pace {
        Pace.of(i, startingAt: paceStart, targets: chunks.indices.map { madeSpeed($0, mode) }, lengths: chunks.map(\.count))
    }
    /// Where this stretch of speech starts: nothing before it to glide from.
    private var paceStart = 0

    /// Leaves the climb: the rest of this reading is at the normal speed.
    func dropEasing() {
        guard ramp != nil else { return }
        ramp = nil
        revoiceNormal()
    }

    /// A tap is probably about to read `raw`: have the voice make its first
    /// piece now, the way `read` will ask for it, so the reading can start
    /// at once. If the tap turns out to be something else, it goes unused.
    func prefetchFirst(_ raw: String) {
        guard settings.engine == .kokoro, kokoro.status == .ready else { return }
        let text = TextPrep.apply(settings.pronunciations, to: TextPrep.clean(raw, options: settings.textOptions))
        let mapped = TextPrep.pieces(text, technical: settings.technicalText, firstMax: firstPieceMax)
        guard let first = mapped.first else { return }
        let stretch = first.technical ? max(speed, settings.technicalSpeed) : speed  // a climb starts at the normal speed
        kokoro.prefetch(first.text, voice: voice(for: first.text), pace: Pace(stretch))
    }

    /// Reads `raw` aloud. `quiet` skips the on-screen "connect headphones"
    /// reminder (for notifications). `carryOn`: a text stopped part-way continues
    /// from there; false when you point at the spot to start from. `onFinish` runs only when it reads to the end.
    @discardableResult
    func read(_ raw: String, source: String, quiet: Bool = false, carryOn: Bool = true, locator: WordLocator? = nil,
              onFinish: (() -> Void)? = nil, onInterrupt: (() -> Void)? = nil) -> Bool {
        if talking {
            Log.write("read: in a voice conversation, not reading (\(source))")
            if !quiet { flash("End the voice conversation first") }
            return false
        }
        // A Phonon voice leaves Kokoro asleep; if this text has Hindi in it,
        // wake Kokoro now so it's ready by the time that line comes up.
        if VoiceCatalog.isPhonon(testVoice ?? settings.voice),
           raw.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
            kokoro.warm(voice: settings.hindiVoice.isEmpty ? "hf_alpha" : settings.hindiVoice)
        }
        // The voice was put to sleep to save memory: wake it and wait (a few
        // seconds) rather than switching to the Apple voice.
        if settings.engine == .kokoro, kokoro.status == .asleep || kokoro.waking {
            kokoro.wake()
            if !quiet { hold("Waking the voice…") }
            let deadline = Date().addingTimeInterval(15)
            func retry() {
                guard kokoro.status == .ready || Date() > deadline else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { retry() }
                    return
                }
                clearNotice()
                _ = readNow(raw, source: source, quiet: quiet, carryOn: carryOn, locator: locator, onFinish: onFinish, onInterrupt: onInterrupt)
            }
            retry()
            return true
        }
        return readNow(raw, source: source, quiet: quiet, carryOn: carryOn, locator: locator, onFinish: onFinish, onInterrupt: onInterrupt)
    }

    private func readNow(_ raw: String, source: String, quiet: Bool, carryOn: Bool, locator: WordLocator?,
                         onFinish: (() -> Void)?, onInterrupt: (() -> Void)?) -> Bool {
        // Speakers only for the one reading "Read anyway" was pressed for.
        audio.speakersAllowed = speakersOnce
        speakersOnce = false
        if audio.speakersAllowed { Log.write("output: speakers allowed for this one reading") }
        // In a call or meeting: nothing that starts on its own makes a sound
        // (notifications, cues, auto-read). A tap asks first, every time.
        let callAllowed = callOnce
        callOnce = false
        duringCall = false
        if settings.pauseForCalls, CallWatch.shared.inCall, !raw.isEmpty {
            if callAllowed {
                duringCall = true
                Log.write("read: in a call, read anyway (media left alone)")
            } else if quiet {
                Log.write("read: in a call, not reading (\(source))")
                return false
            } else if let ask = onInCall {
                Log.write("read: in a call, asked before reading")
                ask { [weak self] in
                    guard let self else { return }
                    self.callOnce = true
                    _ = self.readNow(raw, source: source, quiet: quiet, carryOn: carryOn, locator: locator, onFinish: onFinish, onInterrupt: onInterrupt)
                }
                return false
            }
        }
        if !quiet, audio.target(settings: settings) == nil, let ask = onNoOutput, !raw.isEmpty {
            ask { [weak self] in
                guard let self else { return }
                self.speakersOnce = true
                _ = self.readNow(raw, source: source, quiet: quiet, carryOn: carryOn, locator: locator, onFinish: onFinish, onInterrupt: onInterrupt)
            }
            return false
        }
        let text = TextPrep.apply(settings.pronunciations, to: TextPrep.clean(raw, options: settings.textOptions))
        let mapped = TextPrep.pieces(text, technical: settings.technicalText, firstMax: firstPieceMax)
        technical = mapped.map(\.technical)
        let parts = mapped.map(\.text)
        guard !parts.isEmpty else {
            if !quiet { flash("Nothing to read here") }
            return false
        }
        Log.write("read: \(parts.count) chunks from \(source), \(text.count) chars")
        readingNotification = source.hasPrefix("notification")
        if Log.keepsText, !testMuted {
            // What exactly is being read, so a line that seems skipped can be checked:
            // the full text, with technical lines (read fast) marked.
            let marked = mapped.map { ($0.technical ? "[fast] " : "") + $0.text }.joined(separator: "\n")
            try? marked.write(to: Log.lastRead, atomically: true, encoding: .utf8)
        }
        let fast = mapped.filter(\.technical).count
        if fast > 0 { Log.write("read: \(fast) of \(mapped.count) pieces are code/commands, read fast") }
        readStartedAt = Date()
        // Stopped part-way through this same text before? Carry on from there,
        // unless it was resumed a moment ago (a second tap = from the top).
        let resumable = !source.hasPrefix("notification") && (!source.hasPrefix("auto-read") || source == "auto-read reply")
            && source != "sample" && source != "--say"
        let key = ResumePlaces.key(for: parts)
        var startAt = 0, fromTop = !carryOn
        if carryOn, resumable, settings.resumeReading, let place = resumePlaces.place(for: key, total: parts.count) {
            if let last = lastResumed, last.key == key, Date().timeIntervalSince(last.at) < 8 {
                lastResumed = nil
                fromTop = true
                Log.write("read: tapped again right after carrying on — starting from the top")
            } else {
                startAt = place
                lastResumed = (key, Date())
                Log.write("read: carrying on from sentence \(place + 1) of \(parts.count) (stopped there earlier)")
            }
        }
        lookahead = Date() < deepAheadUntil ? 8 : 4
        firstChunk = startAt
        ramp = easing(parts, from: startAt)
        takesMediaKeys = !quiet && !duringCall && (!testMuted || testMediaKeys)
        let started = start(parts, at: startAt, quiet: quiet, onFinish: onFinish)
        if started {
            if !testMuted { insights?.begin(source: source, parts: parts, startAt: startAt) }
            resumeKey = resumable ? key : nil
            // Stopping the reading before this one may just have saved its place in
            // this same text; starting from the top makes that out of date.
            if fromTop { resumePlaces.forget(key) }
            if startAt > 0, !quiet { flash("Carrying on where you stopped — ask again to start over") }
            self.locator = locator
            locator?.follow(parts)
            lineUpPage(from: startAt)
            startWordTracking()
            self.onInterrupt = onInterrupt
            paragraphOf = mapped.map(\.paragraph)
            if !source.hasPrefix("notification"), source != "sample", source != "read again" {
                history.removeAll { $0 == raw }
                history.insert(raw, at: 0)
                if history.count > 15 { history.removeLast() }
            }
        }
        return started
    }

    /// Has the page read ahead of the first sentence that will be marked on it
    /// (code isn't, nor is a piece without words).
    private func lineUpPage(from start: Int) {
        guard settings.highlightWords, let locator,
              let first = chunks.indices.dropFirst(start).first(where: { i in
                  !(i < technical.count && technical[i]) && chunks[i].contains { $0.isLetter || $0.isNumber }
              }) else { return }
        onFollow?(locator, first)
    }

    /// Captures the current reading so it can be resumed after an interruption.
    func snapshot() -> Snapshot? {
        guard isActive, !chunks.isEmpty else { return nil }
        return Snapshot(chunks: chunks, index: index, paused: state == .paused, technical: technical,
                        locator: locator, paragraphOf: paragraphOf, resumeKey: resumeKey, takesMediaKeys: takesMediaKeys,
                        ramp: ramp, rampEnds: rampEnds)
    }

    /// True while a notification is being read out (they may pause or duck
    /// a playing video differently from ordinary readings).
    private var readingNotification = false

    /// The media policy for what's being read now: notifications can have
    /// their own choice, so a movie pauses for them but ducks for readings.
    private var effectiveMediaPolicy: MediaPolicy {
        guard readingNotification else { return settings.mediaPolicy }
        switch settings.notificationMediaPolicy {
        case .same: return settings.mediaPolicy
        case .duck: return .duck
        case .pause: return .pauseAndResume
        }
    }

    func restore(_ s: Snapshot) {
        readingNotification = false
        // The speeds may have been changed during the interruption.
        ramp = settings.easeLongReadings
            ? s.ramp?.remade(lengths: s.chunks.map(\.count), at: s.index, was: s.rampEnds, now: climbEnds) : nil
        takesMediaKeys = s.takesMediaKeys && !duringCall
        technical = s.technical
        guard start(s.chunks, at: s.index, quiet: true, onFinish: nil) else { return }
        if !testMuted { insights?.begin(source: "resumed", parts: s.chunks, startAt: s.index) }
        // Back to the page: the word highlight picks up where it left off.
        locator = s.locator
        locator?.follow(s.chunks)
        lineUpPage(from: s.index)
        paragraphOf = s.paragraphOf
        resumeKey = s.resumeKey
        startWordTracking()
        Log.write("read: resumed at sentence \(s.index + 1) of \(s.chunks.count)\(s.locator != nil ? ", with highlight" : "")")
        if s.paused { togglePause() }
    }

    @discardableResult
    private func start(_ parts: [String], at startIndex: Int, quiet: Bool, onFinish: (() -> Void)?) -> Bool {
        guard !talking else { return false }
        stop(resumeMedia: false)
        guard let device = audio.target(settings: settings) else {
            if !quiet {
                flash(settings.outputPolicy == .headphonesOnly ? "Connect headphones to listen" : "No allowed output device connected")
            }
            media.resumeOthers()
            return false
        }

        readID += 1
        chunks = parts
        cutOff = [:]
        askedAt = [:]
        heldSince = nil
        total = parts.count
        index = min(startIndex, parts.count - 1)
        paceStart = index
        position = index
        currentText = parts[index]
        self.onFinish = onFinish
        usesKokoro = settings.engine == .kokoro && kokoro.status == .ready
        bakedSpeed = usesKokoro ? speed : 1
        bakedFor = [:]
        leadInIndex = index
        // Ask for the voice first: the engine makes it while the output device
        // opens (over half a second for Bluetooth earbuds that were let go),
        // instead of one after the other.
        fill()
        // Checking whether other media really plays takes a moment; the voice is already on its way.
        if effectiveMediaPolicy == .pauseAndResume, !testMuted, !duringCall, !CallWatch.shared.inCall, !media.hasPaused { media.pauseOthers() }
        // The output opens off the main thread; the reading carries on once
        // it's open (a newer reading or a stop in between cancels this one).
        startToken += 1
        let token = startToken
        setState(.preparing)
        outputReady = false
        audio.prepareAsync(device: device) { [weak self] error in
            guard let self, self.startToken == token else { return }
            self.outputReady = true
            if let error {
                self.readID += 1
                self.kokoro.cancelPending()
                self.chunks = []
                self.requested = []
                self.setState(.idle)
                self.flash("Couldn't start audio: \(error.localizedDescription)")
                return
            }
            self.deviceID = device.id
            self.applyAudioSettings()
            self.startWordTracking()
            // Others are turned down first, off the main thread; the voice
            // waits for that, but never long.
            var begun = false
            let begin = { [weak self] (delay: TimeInterval) in
                guard !begun else { return }
                begun = true
                let go = { [weak self] in
                    guard let self, self.startToken == token, self.state != .paused else { return }
                    self.audio.playSafely()
                }
                if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: go) } else { go() }
            }
            self.quietOthers { fresh in
                // Ducking just reconfigured the output; let it settle before speaking.
                begin(fresh ? 0.3 : 0)
            }
            if !begun {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.longestDuckWait) {
                    guard !begun else { return }
                    if self.startToken == token { Log.write("read: other audio is slow to turn down — starting anyway") }
                    begin(0)
                }
            }
            self.fill()
            // Sentences made while the output was opening are waiting: queue
            // them now. Nothing else would for a one-line reading, and longer
            // ones would wait for their next sentence.
            self.scheduleReady()
        }
        return true
    }

    /// Counts starts and stops only. A speed change also moves `readID` on (the
    /// voice is asked again), but the reading still has to begin.
    private var startToken = 0

    /// The voice starts after this long even if other audio isn't down yet.
    private static let longestDuckWait: TimeInterval = 1

    /// Test only (see `AudioOutput.debugOpenDelay`).
    var debugOpenDelay: Double { get { audio.debugOpenDelay } set { audio.debugOpenDelay = newValue } }

    /// A reading is probably about to start (a tap or shortcut): open the
    /// output now, while the text is still being found. Let go again soon if
    /// nothing plays.
    func prepareOutput() {
        guard state == .idle, !talking, !testMuted, let device = audio.target(settings: settings),
              device.id != audio.currentDevice || !audio.engine.isRunning else { return }
        // Off the main thread: the grab's result and the voice request must not
        // wait behind the earbuds waking up.
        audio.openInBackground(device: device)
        scheduleAudioRelease(after: 8)
    }

    /// A voice conversation has the voice and the output (see `TalkMode`): nothing is read.
    private(set) var talking = false

    /// Stops reading and hands over the output, with other audio turned down or paused for the whole conversation.
    func beginTalk() {
        stop(resumeMedia: false)
        releaseWork?.cancel()
        talking = true
        guard !testMuted else { return }
        switch settings.mediaPolicy {
        case .duck:
            ducker.duck(to: settings.duckLevel) { [weak self] outcome in
                if let self, outcome == .unavailable, self.talking, !self.media.hasPaused { self.media.pauseOthers() }
            }
        case .pauseAndResume: if !media.hasPaused { media.pauseOthers() }
        case .keepPlaying: break
        }
    }

    func endTalk(resumeMedia: Bool) {
        guard talking else { return }
        talking = false
        if resumeMedia { restoreOthers() } else { ducker.release() }
        scheduleAudioRelease(after: 1)
    }

    /// Where the word being heard now sits in the phone link's stream (set per word).
    private(set) var phoneWordPos: Int64 = 0

    func stop(resumeMedia: Bool = true, flushPhone: Bool = true) {
        guard !talking else { return }  // nothing is being read, and the player isn't ours
        if isActive, !chunks.isEmpty {
            Log.write("read: ended at sentence \(min(index + 1, chunks.count)) of \(chunks.count)\(index >= chunks.count ? " (finished)" : " (stopped)")")
            insights?.end(index: index, speed: speed)
        }
        rememberPlace()
        readID += 1
        startToken += 1
        outputReady = true  // a start still waiting on the output is cancelled
        playToken += 1
        audio.player.stop()
        // A reading that simply ended: the phone, a little behind, plays its last words.
        if flushPhone { PhoneLink.shared.flush() }
        kokoro.cancelPending()
        resetTimeline()
        timings = [:]
        locator = nil
        wordTimer?.invalidate()
        wordTimer = nil
        chunks = []
        versions = [:]
        cache = [:]
        failed = []
        requested = []
        scheduled = []
        pausedByRoute = false
        onFinish = nil
        let interrupted = onInterrupt
        onInterrupt = nil
        total = 0
        if resumeMedia { restoreOthers() }
        setState(.idle)
        interrupted?()
    }

    func togglePause() {
        switch state {
        case .speaking, .preparing:
            audio.player.pause()
            ducker.release()
            setState(.paused)
        case .paused:
            guard let device = audio.target(settings: settings) else {
                flash("Connect headphones to keep listening")
                return
            }
            // (Or the output was closed meanwhile, which also emptied the queue.)
            if device.id != deviceID || !audio.engine.isRunning || (!scheduled.isEmpty && audio.player.isEmpty) { restartAt(index, on: device) }
            audio.playSafely()
            quietOthers()
            pausedByRoute = false
            setState(scheduled.isEmpty ? .preparing : .speaking)
        case .idle:
            break
        }
    }

    /// Jumps to the start of the next / previous paragraph.
    func skipParagraph(_ delta: Int) {
        guard isActive, !chunks.isEmpty, paragraphOf.count == chunks.count else { skip(delta); return }
        insights?.skipped()
        let current = paragraphOf[min(index, paragraphOf.count - 1)]
        let target = max(0, current + delta)
        if let i = paragraphOf.firstIndex(where: { $0 == target }) {
            restartAt(i, on: nil)
        } else if delta > 0 {
            stop()
        }
    }

    /// Pauses while another app has a microphone open (a call), checked every second.
    private func watchForCalls(_ on: Bool) {
        callTimer?.invalidate()
        callTimer = nil
        guard on, settings.pauseForCalls, !duringCall else { return }
        callTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .speaking || self.state == .preparing, !self.checkingCall else { return }
                // Asking the audio system about every app can be slow; never on the main thread.
                self.checkingCall = true
                DispatchQueue.global(qos: .utility).async {
                    let onCall = MediaControl.onCall()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.checkingCall = false
                            guard onCall, self.state == .speaking || self.state == .preparing else { return }
                            self.togglePause()
                            self.pausedForCall = true
                            self.flash("Paused — a call is using the microphone")
                        }
                    }
                }
            }
        }
    }

    /// The voice for one chunk: Devanagari text gets the Hindi voice, if chosen.
    /// Phonon speaks only English, so Hindi always goes to a Kokoro Hindi voice then.
    func voice(for text: String) -> String {
        let main = testVoice ?? settings.voice
        guard Self.mostlyDevanagari(text) else { return main }
        if !settings.hindiVoice.isEmpty { return settings.hindiVoice }
        return VoiceCatalog.isPhonon(main) ? "hf_alpha" : main
    }
    /// Test copies only: a voice to use without touching the shared settings.
    var testVoice: String?

    static func mostlyDevanagari(_ text: String) -> Bool {
        var hindi = 0, letters = 0
        for u in text.unicodeScalars where CharacterSet.letters.contains(u) {
            letters += 1
            if (0x0900...0x097F).contains(u.value) { hindi += 1 }
        }
        return letters > 0 && hindi * 3 > letters
    }

    /// Jumps to the sentence whose text starts with `snippet` (from a click on
    /// the page). Returns false when no sentence matches.
    func jump(toTextNear snippet: String) -> Bool {
        guard isActive, !chunks.isEmpty else { return false }
        let want = Self.normalizedWords(snippet)
        guard want.count >= 2 else { return false }
        // The sentence where most of the clicked words stand; the nearest of equals.
        var best: (sentence: Int, words: Int)?
        for i in chunks.indices.sorted(by: { abs($0 - index) < abs($1 - index) }) {
            let have = Self.normalizedWords(chunks[i] + " " + (i + 1 < chunks.count ? chunks[i + 1] : ""))
            for start in 0..<Self.normalizedWords(chunks[i]).count where have[start] == want[0] {
                let same = zip(have[start...], want).prefix { $0 == $1 }.count
                if same >= 2, same > best?.words ?? 0 { best = (i, same) }
            }
        }
        guard let best else { return false }
        Log.write("read: jumped to sentence \(best.sentence + 1) (clicked \(Log.quote(snippet, 30)))")
        restartAt(best.sentence, on: nil)
        return true
    }

    private static func normalizedWords(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map { normalizedWord(String($0)) }.filter { !$0.isEmpty }
    }

    func skip(_ delta: Int) {
        guard isActive, !chunks.isEmpty else { return }
        insights?.skipped()
        restartAt(max(0, min(chunks.count - 1, index + delta)), on: nil)
    }

    func changeSpeed(by delta: Double) {
        if climbing != nil { nudgeClimb(by: delta); return }
        let next = (max(0.7, min(4.0, speed + delta)) * 20).rounded() / 20
        switch speedMode {
        case .normal: settings.speed = next
        case .boost: settings.boostSpeed = next
        case .slow: settings.slowSpeed = next
        }
        flash(String(format: speedMode == .boost ? "Boost %.2g×" : speedMode == .slow ? "Slow %.2g×" : "Speed %.2g×", next))
    }

    /// The speed keys during a climb (see `SpeedRamp.nudge`).
    private func nudgeClimb(by delta: Double) {
        _ = remakeClimb()  // a slider moved just before
        let next = SpeedRamp.nudge(normal: settings.speed, top: settings.easeTo, heard: currentSpeed, by: delta)
        settings.speed = next.normal
        settings.easeTo = next.top
        ramp = SpeedRamp(lengths: chunks.map(\.count), from: index, low: next.heard, high: next.top)
        flash(String(format: "Speed %.2g×", currentSpeed))
        // Several presses in a row re-voice once.
        revoice?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.ramp != nil else { return }
            self.speedChanged(force: true)
        }
        revoice = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    private var revoice: DispatchWorkItem?

    /// Switches between your normal speed and the boost speed, gliding over
    /// a third of a second without restarting the sentence.
    func setBoost(_ on: Bool) {
        setSpeedMode(on ? .boost : .normal)
    }

    /// Glides to the mode's speed on the player right away, and re-voices what
    /// comes next at that speed (see `speedChanged`).
    func setSpeedMode(_ mode: SpeedMode, quiet: Bool = false) {
        guard mode != speedMode else { return }
        speedMode = mode
        if !quiet {
            flash(String(format: mode == .boost ? "Boost %.2g×" : mode == .slow ? "Slow %.2g×" : "Normal speed %.2g×", speed))
        }
        if !switchInstantly() { speedChanged() }
    }

    /// Switches to the ready-made audio of the new speed mode at the next gap
    /// between words: the current audio fades out over a few milliseconds in
    /// that gap and the other version fades in at the same word. Nothing is
    /// made, so there's no wait, no gap and no repeated word. Returns false
    /// when the other version isn't there (then `speedChanged` re-voices).
    private func switchInstantly() -> Bool {
        guard usesKokoro, isActive, let playing = scheduled.first else {
            if isActive { Log.write("speed switch: nothing queued (sentence \(index + 1), state \(state), cached \(cache.keys.sorted()), requested \(requested.sorted()))") }
            return false
        }
        guard let old = cache[playing], let new = versions[playing]?[speedMode], let frames = chunkFrames[playing] else {
            Log.write("speed switch: no ready version for sentence \(playing + 1) (versions: \(versions[playing].map { "\($0.keys.count)" } ?? "none"))")
            return false
        }
        let oldWords = versions[playing]?.values.first { $0.buffer === old }?.words ?? []
        guard !oldWords.isEmpty, oldWords.count == new.words.count else {
            Log.write("speed switch: versions don't line up (\(oldWords.count) vs \(new.words.count) words)")
            return false
        }
        let rate = old.format.sampleRate
        let at = max(0, min(audio.player.position - frames.start, Int(old.frameLength)))
        let now = Double(at) / rate
        // Still in the silence that lets the earbuds wake: keep what's left of it.
        let quiet = max(0, frames.start - audio.player.position)
        // A word far enough ahead to schedule the cut cleanly.
        let k = oldWords.firstIndex { $0.start >= now + 0.08 }
        func gapMiddle(_ w: [SpokenWord], _ k: Int) -> Double {
            k > 0 ? (w[k - 1].end + w[k].start) / 2 : max(0, w[k].start - 0.03)
        }
        // Cut in the pause before word k — or right here if we're already past
        // the middle of that pause (it's silence either way) — and start the new
        // version the same distance before the same word.
        var cutOld = Int(old.frameLength), cutNew: Int = 0
        if let k {
            let oldTime = max(gapMiddle(oldWords, k), now + 0.02)
            let lead = max(0, oldWords[k].start - oldTime)
            let newFloor = k > 0 ? new.words[k - 1].end : 0
            cutOld = Int(oldTime * rate)
            cutNew = Int(max(newFloor, new.words[k].start - lead) * rate)
        }
        // Nothing left of this sentence (only its "done" signal is pending):
        // carry on from the next one at the new speed.
        let sentenceOver = k == nil && cutOld <= at
        guard cutOld > at || sentenceOver else { return false }

        bakedSpeed = speed
        // Sentences still being made are kept: they come with every speed, and
        // the version for the new mode is picked when they arrive.
        playToken += 1
        let token = playToken
        audio.player.stop()
        chunkFrames = [:]
        scheduled = []
        // 1. The rest of what you're hearing, to the gap, fading out at the very end.
        let head = slice(old, from: at, to: cutOld, fadeIn: false, fadeOut: k != nil)
        audio.player.scheduleSilence(frames: quiet)
        var cursor = quiet
        if let head {
            if k == nil {
                // No word left: this sentence plays out at its speed; switch from the next.
                audio.player.schedule(head) { [weak self] in self?.finished(playing, token: token) }
                scheduled = [playing]
                chunkFrames[playing] = (quiet - at, Int(old.frameLength))
            } else {
                audio.player.schedule(head)
            }
            cursor += Int(head.frameLength)
        }
        // 2. The new speed from that same word.
        if k != nil, let tail = slice(new.buffer, from: cutNew, to: Int(new.buffer.frameLength), fadeIn: true, fadeOut: false) {
            audio.player.schedule(tail) { [weak self] in self?.finished(playing, token: token) }
            scheduled = [playing]
            // Positions in the new version line up with what's heard, for the highlight.
            chunkFrames[playing] = (cursor - cutNew, Int(new.buffer.frameLength))
            cache[playing] = new.buffer
            timings[playing] = new.timings
            cursor += Int(tail.frameLength)
        }
        scheduledFrames = cursor
        // 3. Everything after: the ready-made versions, or made again.
        for (i, byMode) in versions where i > playing {
            if let v = byMode[speedMode] { cache[i] = v.buffer; timings[i] = v.timings; bakedFor[i] = pace(i, speedMode) }
            else { cache[i] = nil; requested.remove(i) }
        }
        for i in cache.keys where i > playing && versions[i] == nil { cache[i] = nil; requested.remove(i) }
        bakedFor[playing] = pace(playing, speedMode)
        index = playing
        if sentenceOver {
            cache[playing] = nil
            versions[playing] = nil
            index = playing + 1
        }
        if state != .paused { audio.playSafely() }
        applyAudioSettings()
        scheduleReady()
        fill()
        let said = { (w: SpokenWord) in (self.chunks[playing] as NSString).substring(with: w.range) }
        Log.write("speed switch: instant in chunk \(playing) at \(String(format: "%.2f", now)) s, \(k.map { "between \(Log.quote($0 > 0 ? said(oldWords[$0 - 1]) : "")) and \(Log.quote(said(oldWords[$0]))) (word \($0) of \(oldWords.count))" } ?? "at sentence end")")
        return true
    }

    /// A copy of `buffer` from `from` to `to`, with 6 ms fades where asked.
    private func slice(_ buffer: AVAudioPCMBuffer, from: Int, to: Int,
                       fadeIn: Bool, fadeOut: Bool) -> AVAudioPCMBuffer? {
        let n = Int(to - from)
        guard n > 0, let out = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(n)),
              let src = buffer.floatChannelData, let dst = out.floatChannelData else { return nil }
        out.frameLength = AVAudioFrameCount(n)
        dst[0].update(from: src[0] + Int(from), count: n)
        let fade = min(n / 2, Int(buffer.format.sampleRate * 0.006))
        for j in 0..<fade {
            let g = Float(j) / Float(fade)
            if fadeIn { dst[0][j] *= g }
            if fadeOut { dst[0][n - 1 - j] *= g }
        }
        return out
    }

    /// Applies volume, and speed on the player at once (or gliding, with
    /// `ramp`); with Kokoro, upcoming sentences are regenerated at the new
    /// speed by `speedChanged` for full clarity.
    func applyAudioSettings() {
        guard !talking else { return }  // `TalkVoice` sets its own
        // Kokoro audio is always made at the speed it plays at (speed changes
        // re-voice it), so it never goes through the time-stretch; only the
        // Apple voice, made at one speed, is sped up by the player.
        audio.apply(speedStretch: usesKokoro ? 1 : speed / bakedSpeed, volume: testMuted ? 0 : settings.volume)
    }

    /// New speed without stretching anything: the audio playing now carries on
    /// untouched up to a word ~0.4 s ahead, the sentence is re-voiced from that
    /// word at the new speed meanwhile, and playback switches there. Everything
    /// queued after it is made again at the new speed.
    /// `force`: what's made is out of date even though the speed setting is the same.
    func speedChanged(force: Bool = false) {
        guard usesKokoro, isActive, force || abs(speed - bakedSpeed) > 0.01 else {
            applyAudioSettings()
            return
        }
        Log.write("speed switch: re-voicing (no ready-made version)")
        bakedSpeed = speed
        versions = [:]  // the speed values changed: ready-made versions are stale
        readID += 1
        kokoro.cancelPending()
        failed = []
        leadInIndex = nil
        guard let playing = scheduled.first, let buffer = cache[playing], let frames = chunkFrames[playing] else {
            // Nothing playing yet: make what's next at the new speed.
            cache = [:]
            requested = []
            paceStart = index
            fill()
            return
        }
        let rate = buffer.format.sampleRate
        let at = max(0, min(audio.player.position - frames.start, Int(buffer.frameLength)))
        let now = Double(at) / rate
        let quiet = max(0, frames.start - audio.player.position)  // the earbuds still waking
        let margin = 0.6  // time to make the new audio before it's needed
        // The switch point: the first word starting at least `margin` from now —
        // in this sentence, or else in the next one (already made), so there's
        // always untouched audio playing while the new speed is prepared.
        var switchChunk = playing
        var switchWord = (timings[playing] ?? []).first { $0.start >= now + margin }
        let leftHere = Double(Int(buffer.frameLength) - at) / rate
        if switchWord == nil, playing + 1 < chunks.count, cache[playing + 1] != nil, scheduled.contains(playing + 1) {
            switchChunk = playing + 1
            switchWord = (timings[playing + 1] ?? []).first { $0.start >= margin - leftHere }
        }
        // Untouched pieces: the rest of this sentence, plus the next one up to
        // the switch word when the switch is there.
        var pieces: [(AVAudioPCMBuffer, Int, Int)] = []
        let cutHere = switchChunk == playing ? switchWord.map { Int($0.start * rate) } : nil
        pieces.append((buffer, at, min(cutHere ?? Int(buffer.frameLength), Int(buffer.frameLength))))
        if switchChunk == playing + 1, let nextBuffer = cache[playing + 1] {
            let end = switchWord.map { Int($0.start * nextBuffer.format.sampleRate) } ?? Int(nextBuffer.frameLength)
            pieces.append((nextBuffer, 0, min(end, Int(nextBuffer.frameLength))))
        }

        playToken += 1
        audio.player.stop()
        chunkFrames = [:]
        scheduledFrames = 0
        scheduled = []
        cache = [:]
        requested = []
        let token = playToken
        let resumeAt = switchWord == nil ? switchChunk + 1 : switchChunk
        let last = resumeAt >= chunks.count
        audio.player.scheduleSilence(frames: quiet)
        var keep = quiet
        for (n, (src, from, to)) in pieces.enumerated() where to > from {
            let count = to - from
            guard let piece = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: AVAudioFrameCount(count)),
                  let s = src.floatChannelData, let d = piece.floatChannelData else { continue }
            piece.frameLength = AVAudioFrameCount(count)
            d[0].update(from: s[0] + Int(from), count: Int(count))
            let isLast = last && n == pieces.count - 1
            audio.player.schedule(piece) { [weak self] in
                // The last sentence played out: that's the end of the reading.
                if isLast, self?.playToken == token { self?.finishNaturally() }
            }
            keep += count
        }
        if last, keep == quiet {  // the last word is already on its way: just end once it's heard
            audio.player.scheduleSilence(frames: 1) { [weak self] in
                if self?.playToken == token { self?.finishNaturally() }
            }
        }
        scheduledFrames = keep
        switchAt = Date().addingTimeInterval(Double(keep) / rate)
        if let switchWord, switchChunk < chunks.count {
            // Re-voice that sentence from the switch word.
            cutOff[switchChunk, default: 0] += switchWord.range.location
            chunks[switchChunk] = (chunks[switchChunk] as NSString).substring(from: switchWord.range.location)
            timings[switchChunk] = nil
        }
        index = resumeAt
        paceStart = resumeAt
        position = min(resumeAt, chunks.count)
        if state != .paused { audio.playSafely() }
        applyAudioSettings()
        if index < chunks.count { fill() }
    }

    /// Debug: playing chunk, player stretch ratio, and the speed it was made at.
    var debugSpeedState: String {
        let head = scheduled.first ?? index
        return String(format: "chunk %d, mode %@, speed %.2f, made at %.3f→%.3f, stretch %@, queued %d, delay %d ms",
                      head, "\(speedMode)", speed, bakedFor[head]?.from ?? -1, bakedFor[head]?.to ?? -1, audio.stretch.bypass ? "off" : String(format: "%.2f", audio.stretch.rate),
                      scheduled.count, Int(audio.outputLatency * 1000))
    }


    private func finishNaturally() {
        let done = onFinish
        onInterrupt = nil
        stop(resumeMedia: done == nil, flushPhone: false)
        done?()
    }

    // MARK: Pipeline

    private func fill() {
        let end = min(index + lookahead, chunks.count)
        guard index < end else { return }
        for i in index..<end where !requested.contains(i) {
            requested.insert(i)
            synthesize(i)
        }
    }

    private func synthesize(_ i: Int) {
        let id = readID, normalAsked = normalID
        let text = chunks[i]
        // Nothing speakable (a form blank, a row of dashes): skip it outright
        // instead of asking the engine and waiting on an empty answer.
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
            failed.insert(i)
            scheduleReady()
            return
        }
        // The other speed modes, made from the same voice pass for instant switches.
        let modeSpeeds = Dictionary(uniqueKeysWithValues: SpeedMode.allCases.map { ($0, pace(i, $0)) })
        let primary = pace(i, speedMode)
        // The first sentence of a reading is made at one speed only, so it
        // starts as fast as possible; every later one comes at all speeds.
        let also = i == leadInIndex ? [] : Array(Set(modeSpeeds.values.filter { !$0.isClose(to: primary) }))
        let kokoroSession = usesKokoro
        let asked = Date()
        askedAt[i] = asked
        Task {
            let result: SpeechAudio?
            if kokoroSession {
                result = await kokoro.synthesize(text, voice: voice(for: text), pace: primary, also: also).result.value
            } else {
                result = await apple.synthesize(text, voiceID: settings.appleVoiceID, speed: 1)
            }
            guard id == readID else { return }
            // Made in boost or slow, and since then the normal speed changed: its
            // normal version is out of date.
            let normalIsOld = normalAsked != normalID
            if normalIsOld, speedMode == .normal {
                requested.remove(i)
                fill()
                return
            }
            if i == leadInIndex {
                Log.write("read: first piece voiced in \(Int(Date().timeIntervalSince(asked) * 1000)) ms (\(text.count) chars)")
            }
            @MainActor func version(_ a: SpeechAudio) -> Version? {
                // The short first piece stops mid-sentence: keep only a breath after it.
                let midSentence = i == leadInIndex && !(text.last.map { ".!?:;…".contains($0) } ?? true)
                guard let (buffer, shift) = audio.buffer(for: a, tail: midSentence ? 0.02 : 0.14) else { return nil }
                let duration = Double(buffer.frameLength) / buffer.format.sampleRate
                let raw = a.words.isEmpty ? SpokenWord.estimated(for: text, duration: duration - shift) : a.words
                let words = raw.map { SpokenWord(range: $0.range, start: $0.start + shift, end: $0.end + shift) }
                return Version(buffer: buffer, words: words, timings: SpokenWord.grouped(words))
            }
            if let result, let main = version(result) {
                // The engine makes one piece at a time: this one's turn began
                // when it was asked for, or when the one before was done.
                voicePace.made(chars: text.count, took: Date().timeIntervalSince(max(asked, lastMade)),
                               seconds: Double(main.buffer.frameLength) / main.buffer.format.sampleRate, short: i == leadInIndex)
                lastMade = Date()
                if kokoroSession, also.isEmpty, modeSpeeds.values.contains(where: { !$0.isClose(to: primary) }) {
                    // First sentence: made at one speed to start fast; its other
                    // speeds follow in the background for instant switches.
                    let others = Array(Set(modeSpeeds.values.filter { !$0.isClose(to: primary) }))
                    Task {
                        guard let more = await kokoro.synthesize(text, voice: voice(for: text), pace: others[0], also: Array(others.dropFirst())).result.value,
                              id == readID, chunks.indices.contains(i), chunks[i] == text else { return }
                        var all = more.alternates
                        all[others[0]] = more
                        for (mode, sp) in modeSpeeds where versions[i]?[mode] == nil && (mode != .normal || normalAsked == normalID) {
                            if let a = all.first(where: { $0.key.isClose(to: sp) })?.value, let v = version(a) { versions[i]?[mode] = v }
                        }
                    }
                }
                if kokoroSession {
                    var byMode: [SpeedMode: Version] = [:]
                    for (mode, sp) in modeSpeeds where mode != .normal || !normalIsOld {
                        if sp.isClose(to: primary) { byMode[mode] = main }
                        else if let alt = result.alternates.first(where: { $0.key.isClose(to: sp) })?.value { byMode[mode] = version(alt) }
                    }
                    versions[i] = byMode
                }
                // The speed mode may have changed while this was being made.
                let use = (kokoroSession ? versions[i]?[speedMode] : nil) ?? main
                cache[i] = use.buffer
                timings[i] = use.timings
                bakedFor[i] = kokoroSession ? (versions[i]?[speedMode] != nil ? modeSpeeds[speedMode] : primary) : Pace(1)
            } else {
                failed.insert(i)
                Log.write("read: chunk \(i) produced no audio")
            }
            scheduleReady()
        }
    }

    /// Test only: every piece of audio reaches the player this much late, as
    /// when the voice can't keep up.
    var debugVoiceDelay: TimeInterval = 0
    private var debugDelayed = false

    /// False while this reading's output is still opening: sentences that
    /// arrive meanwhile wait, and are queued as soon as it's open.
    private var outputReady = true

    private func scheduleReady() {
        guard outputReady else { return }
        if debugVoiceDelay > 0, !debugDelayed {
            let token = playToken
            DispatchQueue.main.asyncAfter(deadline: .now() + debugVoiceDelay) { [weak self] in
                guard let self, token == self.playToken else { return }
                self.debugDelayed = true
                self.scheduleReady()
                self.debugDelayed = false
            }
            return
        }
        let token = playToken
        var next = (scheduled.last ?? index - 1) + 1
        while next < chunks.count, next < index + lookahead {
            if failed.contains(next) {
                // Skip a chunk that can't be voiced, wherever it is in the
                // queue, so one dead sentence never leaves a gap in the sound.
                if scheduled.isEmpty, next == index { index += 1 }
                next += 1
                continue
            }
            guard let buffer = cache[next] else { break }
            let i = next
            if let due = switchAt {
                // How the new-speed audio met the switch point (negative = a gap).
                Log.write("speed switch: new audio ready \(Int(due.timeIntervalSinceNow * 1000)) ms before the switch")
                switchAt = nil
            }
            if scheduled.isEmpty {
                if holdsBack(from: i) { return }
                startSound(at: i, with: buffer)
            }
            scheduled.append(i)
            chunkFrames[i] = (scheduledFrames, Int(buffer.frameLength))
            scheduledFrames += Int(buffer.frameLength)
            audio.player.schedule(buffer) { [weak self] in self?.finished(i, token: token) }
            next += 1
        }
        if index >= chunks.count, scheduled.isEmpty, !chunks.isEmpty {
            finishNaturally()
            return
        }
        if state == .preparing, !scheduled.isEmpty { setState(.speaking) }
        if let first = scheduled.first { show(first) }
    }

    /// Chunk `i` is ready and nothing is playing: true to wait a little longer,
    /// because the voice is being made so slowly that it would fall silent again
    /// after this. (Each new piece asks again; so does a timer at the end.)
    private func holdsBack(from i: Int) -> Bool {
        // The quiet while the earbuds wake counts too, and nobody minds a short breath.
        var ready = (readStartedAt == nil ? 0 : cache[i].map(quietFirst) ?? 0) + 0.15, next = i
        // After a speed change the piece before is still playing.
        ready += Double(max(0, scheduledFrames - audio.player.position)) / audio.format.sampleRate
        while next < chunks.count, let b = cache[next] {
            ready += Double(b.frameLength) / b.format.sampleRate
            next += 1
        }
        let elapsed = askedAt[next].map { Date().timeIntervalSince(max($0, lastMade)) } ?? 0
        let since = heldSince ?? Date()
        let left = VoicePace.longestHold - Date().timeIntervalSince(since)
        guard left > 0, next < chunks.count, requested.contains(next), voicePace.runsDry(ready: ready, coming: chunks[next...].prefix(3).map(\.count), elapsed: elapsed) else {
            if let heldSince { Log.write("read: held back \(Int(Date().timeIntervalSince(heldSince) * 1000)) ms to make more first (the Mac is busy); \(next - i) sentences ready") }
            heldSince = nil
            return false
        }
        if heldSince == nil {
            heldSince = since
            let token = playToken
            DispatchQueue.main.asyncAfter(deadline: .now() + left + 0.01) { [weak self] in
                guard let self, token == self.playToken, self.heldSince != nil else { return }
                self.scheduleReady()
            }
        }
        return true
    }

    /// The first sound of a reading, or the first after the voice ran dry.
    private func startSound(at i: Int, with buffer: AVAudioPCMBuffer) {
        if let t0 = readStartedAt {
            Log.write("read: first audio after \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            readStartedAt = nil
            let quiet = Int(audio.format.sampleRate * quietFirst(before: buffer))
            audio.player.scheduleSilence(frames: quiet)
            scheduledFrames += quiet
        }
        guard let since = drySince else { return }
        drySince = nil
        Log.write("read: the voice was \(Int(Date().timeIntervalSince(since) * 1000)) ms late for sentence \(i + 1)")
        // The Mac is busy. Make more ahead for the next half hour.
        deepAheadUntil = Date().addingTimeInterval(30 * 60)
        if lookahead < 8 {
            lookahead = 8
            Log.write("read: the Mac is busy; making 8 sentences ahead for the next 30 minutes")
            fill()
        }
    }
    /// Silence before the first word: what's left of the earbuds' waking time.
    private func quietFirst(before buffer: AVAudioPCMBuffer) -> TimeInterval {
        VoicePace.quietFirst(open: Date().timeIntervalSince(audio.openedAt), lead: AudioOutput.leadIn(buffer),
                             rate: audio.stretch.bypass ? 1 : Double(audio.stretch.rate))
    }
    /// When the sound ran out mid-reading.
    private var drySince: Date?

    private func finished(_ i: Int, token: Int) {
        guard token == playToken, scheduled.first == i else { return }
        scheduled.removeFirst()
        cache[i] = nil
        versions[i] = nil
        index = i + 1
        if index >= chunks.count {
            finishNaturally()
            return
        }
        if let next = scheduled.first { show(next) } else if state == .speaking {
            // Ran out of audio mid-reading: the next sentence isn't ready yet.
            Log.write("read: waiting for sentence \(index + 1) (requested: \(requested.contains(index)), failed: \(failed.contains(index)))")
            drySince = Date()
            setState(.preparing)
        }
        fill()
        scheduleReady()
    }

    private func show(_ i: Int) {
        // Chunks made before a speed change carry their old speed; correct it.
        position = i + 1
        currentText = chunks[i]
    }

    /// Drops the player queue and continues from chunk `i` (skip, device switch).
    private func restartAt(_ i: Int, on device: OutputDevice?) {
        playToken += 1
        audio.player.stop()
        PhoneLink.shared.flush()
        resetTimeline()
        if let device {
            try? audio.prepare(device: device)
            deviceID = device.id
        }
        scheduled = []
        if i != index { locator?.expectJump() }
        index = i
        show(i)
        let wasPaused = state == .paused
        if !wasPaused { audio.playSafely() }
        fill()
        scheduleReady()
        if !wasPaused, scheduled.isEmpty { setState(.preparing) }
    }

    // MARK: Following along

    /// Follows words only when something shows them: a page to mark, or the
    /// bar highlight. 20 checks a second is smooth for speech even at 3x.
    private func startWordTracking() {
        wordTimer?.invalidate()
        wordTimer = nil
        guard isActive, (locator != nil && settings.highlightWords) || settings.highlightWordsInBar else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackWord() }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        wordTimer = timer
    }

    private func resetTimeline() {
        drySince = nil
        heldSince = nil
        chunkFrames = [:]
        scheduledFrames = 0
        setSpoken(nil)
    }

    /// Finds the word being heard right now from the player's position, minus
    /// the output delay (large on Bluetooth), and reports it when it changes.
    private func trackWord() {
        guard state == .speaking else { return }
        // What you hear now left the player this long ago: the earbuds' delay plus
        // the time-stretch and limiter look-ahead, and your own timing nudge.
        // Finding the word and drawing the marker takes a moment too: ask that much ahead.
        guard let heard = audio.player.heard(delay: audio.outputLatency + settings.highlightOffset - Self.markerTime) else { return }
        guard let chunk = scheduled.first(where: { i in
            chunkFrames[i].map { heard >= $0.start && heard < $0.start + $0.length } ?? false
        }), let frames = chunkFrames[chunk], let words = timings[chunk] else { return }
        let secs = Double(heard - frames.start) / audio.format.sampleRate
        // Before a sentence's first word (the pause between sentences) there's
        // no new word yet: keep the last one lit rather than clearing the marker,
        // which used to make it blink off — and often vanish — every sentence.
        guard let w = words.lastIndex(where: { $0.start <= secs }) else { return }
        setSpoken((chunk, w))
    }

    private static let markerTime = 0.08

    private func setSpoken(_ s: (chunk: Int, word: Int)?) {
        guard s?.chunk != spoken?.chunk || s?.word != spoken?.word else { return }
        spoken = s
        guard let s, let w = timings[s.chunk]?[s.word], s.chunk < chunks.count else {
            if spokenRange != nil { spokenRange = nil }
            onWord?(nil, "", nil, locator)
            return
        }
        let text = chunks[s.chunk] as NSString
        guard NSMaxRange(w.range) <= text.length else { return }
        // Only redraw the bar per word when it shows the word.
        if settings.highlightWordsInBar { spokenRange = s.chunk == position - 1 ? w.range : nil }
        // The phone link taps after the effects, so only the device's own delay applies.
        phoneWordPos = PhoneLink.shared.heardPosition(delay: audio.outputLatency - audio.effectsLatency)
        // Code read fast is shortened, so it can't be followed on the page.
        let isTechnical = s.chunk < technical.count && technical[s.chunk]
        if locator != nil, settings.highlightWords {
            if isTechnical {
                // Code read fast can't be followed on the page; keep the last
                // word lit (clearing it also threw away the finder's place).
            } else {
                let rest = text.substring(from: NSMaxRange(w.range))
                onWord?(text.substring(with: w.range), String(rest.prefix(60)),
                        SpokenPlace(sentence: s.chunk, range: NSRange(location: w.range.location + cutOff[s.chunk, default: 0], length: w.range.length)), locator)
            }
        }
    }

    // MARK: Headphones

    /// The system stopped the audio engine mid-reading: restart it and carry
    /// on, instead of going silent.
    private func engineReset() {
        guard isActive, let device = audio.target(settings: settings) else { return }
        let at = scheduled.first ?? index
        let wasPaused = state == .paused
        // The voice waits in its queue: go on from the very word it stopped at.
        // (Still opening: the reading starts by itself once it's done.)
        guard outputReady else { return }
        // Paused for long, the output closed: resuming opens it again.
        if wasPaused, audio.player.isEmpty { return }
        do { try audio.prepare(device: device) } catch {
            Log.write("read: audio was reset and didn't come back (\(error.localizedDescription)) — sentence \(at + 1) again")
            restartAt(at, on: device)
            if wasPaused { audio.player.pause() }
            return
        }
        deviceID = device.id
        Log.write("read: audio was reset by the system — carrying on in sentence \(at + 1)")
        if !wasPaused { audio.playSafely() }
    }

    private func routeChanged() {
        guard isActive else { return }
        let target = audio.target(settings: settings)
        if target == nil {
            guard state != .paused else { return }
            if settings.pauseOnDisconnect {
                audio.player.pause()
                pausedByRoute = true
                setState(.paused)
                flash("Headphones disconnected — paused")
            } else {
                stop()
                flash("Headphones disconnected — stopped")
            }
        } else if let target, target.id != deviceID {
            if pausedByRoute {
                pausedByRoute = false
                restartAt(index, on: target)
                setState(scheduled.isEmpty ? .preparing : .speaking)
                flash("Resumed on \(target.name)")
            } else if state != .paused {
                restartAt(index, on: target)
            }
        }
    }

    // MARK: Helpers

    private func setState(_ s: State) {
        guard s != state else { return }
        insights?.speaking(s == .speaking)
        if s == .idle || state == .idle { watchForCalls(s != .idle) }
        state = s
        onStateChange?(s)
        releaseWork?.cancel()
        releaseWork = nil
        if s == .idle { scheduleAudioRelease(after: 8) }
        if s == .paused { scheduleAudioRelease(after: 60) }
    }

    /// Lets go of the output device once nothing is playing. A running audio
    /// engine keeps a (silent) stream open to the earbuds, and multipoint earbuds
    /// treat that as "the Mac is playing": they keep switching back to the Mac
    /// and the phone loses its audio for seconds at a time.
    private var releaseWork: DispatchWorkItem?
    private func scheduleAudioRelease(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.talking, self.state == .idle || self.state == .paused else { return }
            if self.audio.shutdown() { Log.write("audio: released the output device (nothing playing)") }
        }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// A notice that stays until `clearNotice` (e.g. "Read it? Press ⌃⌥N").
    func hold(_ message: String) {
        notice = message
    }

    func clearNotice() { notice = nil }

    /// Resumes media paused for a chain of readings (announcement → answer → body).
    func resumeMedia() { if !talking { restoreOthers() } }

    /// Ducks (or, if that isn't possible, pauses) other audio per the media
    /// setting — only when something else is actually playing. `then` gets true
    /// when the output was just reconfigured and speech should wait a moment.
    private func quietOthers(then: ((Bool) -> Void)? = nil) {
        guard effectiveMediaPolicy == .duck, !testMuted || testDucking, !duringCall, !CallWatch.shared.inCall else { then?(false); return }
        ducker.duck(to: settings.duckLevel) { [weak self] outcome in
            if let self, outcome == .unavailable, self.isActive, !self.media.hasPaused { self.media.pauseOthers() }
            then?(outcome == .fresh)
        }
    }

    private func restoreOthers() {
        ducker.release()
        media.resumeOthers()
    }

    func flash(_ message: String) {
        notice = message
        Log.write("notice: \(message)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.notice == message { self?.notice = nil }
        }
    }
}
