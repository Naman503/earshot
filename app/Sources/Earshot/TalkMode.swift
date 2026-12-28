import AppKit
import AVFoundation
import EarshotCore

/// A hands-free voice conversation with Claude: the microphone (`TalkMic`), macOS's
/// recogniser (`TalkEars`), Claude (`TalkBrain`), a second Claude for tasks (`TalkWork`)
/// and Earshot's voice (`TalkVoice`), with `TalkFlow` deciding whose turn it is. All of it exists only while a conversation is on.
@MainActor
final class TalkMode {
    /// On, off, or whether there's something for Esc to stop.
    var onChange: (() -> Void)?
    private(set) var isOn = false
    var canHush: Bool { flow.phase == .speaking || flow.phase == .thinking }

    private let reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings
    private let voice: TalkVoice, brain = TalkBrain(), work = TalkWork(), pill = TalkPill()
    private var source: TalkSource?, ears: TalkHearing?
    private var flow = TalkFlow(), cutter = SentenceCutter()
    /// Goes up when a conversation starts or ends, so nothing late from an earlier one counts.
    private var talkID = 0
    private var waits = 0
    private var line = ""
    private var lastActive = Date(), idleTimer: Timer?
    private var hangingUp = false, isReady = false
    /// The call so far, for the work session.
    private var lines: [TalkTask.Line] = [], reply = ""
    /// What the work session has to say, once nobody is speaking.
    private var news: [(sentences: [String], note: String)] = [], newsTimer: Timer?
    /// An answer is being read, and whether this turn cut into that, or into any speech.
    private var readingNews = false, cutNews = false, cutVoice = false
    /// Goes up with everything sent; each can be handed over once.
    private var sends = 0, handed = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// Ends by itself after this long without a word from either side.
    private static let longestQuiet: TimeInterval = 120
    /// Without a first word from Claude.
    private static let longestThought: TimeInterval = 40
    /// Quiet before the work session's answer is read.
    private static let newsPause: TimeInterval = 0.8
    /// After a half sentence, how long to wait for the rest.
    private static let restWait: TimeInterval = 1.2

    init(reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings) {
        self.reader = reader
        self.audio = audio
        self.kokoro = kokoro
        self.settings = settings
        voice = TalkVoice(reader: reader, audio: audio, kokoro: kokoro, settings: settings)
        voice.onPlayed = { [weak self] in
            self?.lastActive = Date()
            self?.take(.played($0))
        }
        voice.onRoute = { [weak self] in self?.minePlaying() }
        voice.onEmpty = { [weak self] in self?.voiceEmpty() }
        voice.onSound = { [weak self] in self?.replyHeard() }
        voice.onLost = { [weak self] in self?.end("Headphones disconnected") }
        brain.onEvent = { [weak self] in self?.claude($0) }
        work.onEvent = { [weak self] in self?.worked($0) }
        pill.onEnd = { [weak self] in self?.end() }
    }

    // MARK: Start and end

    func toggle() { isOn ? end() : begin() }

    private func begin() {
        guard #available(macOS 26, *) else { reader.flash("Talking needs macOS 26"); return }
        guard TalkBrain.available else { reader.flash("Talking needs the claude command"); return }
        guard !CallWatch.shared.inCall else { reader.flash("Another app is using the microphone"); return }
        guard !PhoneLink.shared.phoneOnly else { reader.flash("Talking works on the Mac, not over the phone"); return }
        guard audio.target(settings: settings) != nil else { reader.flash("Connect headphones to talk"); return }
        isOn = true
        talkID += 1
        let id = talkID
        show("Starting…")
        onChange?()
        Task {
            if source == nil {
                // macOS asks the first time.
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    guard id == talkID else { return }
                    end("Allow Earshot under Privacy & Security, Microphone")
                    return
                }
            }
            guard id == talkID else { return }
            guard let locale = await TalkEars.locale() else {
                if id == talkID { end("macOS has no English speech recognition yet. Switch on Dictation in Keyboard settings") }
                return
            }
            guard id == talkID else { return }
            listen(with: TalkEars(locale: locale), id)
        }
    }

    private func listen(with ears: TalkHearing, _ id: Int) {
        flow = TalkFlow()
        cutter = SentenceCutter()
        hangingUp = false
        isReady = false
        lines = []
        reply = ""
        news = []
        readingNews = false
        cutNews = false
        cutVoice = false
        lastActive = Date()
        reader.beginTalk()
        guard voice.begin() else { end("Connect headphones to talk"); return }
        guard brain.start() else { end("Claude couldn't be started"); return }
        self.ears = ears
        ears.onEvent = { [weak self] in if self?.talkID == id { self?.heard($0) } }
        let source = source ?? TalkMic()
        self.source = source
        source.onSamples = { [weak ears] in ears?.take($0) }
        source.onLost = { [weak self] why in
            DispatchQueue.main.async { MainActor.assumeIsolated { if self?.talkID == id { self?.end(why) } } }
        }
        source.start()
        watch()
        if kokoro.status == .asleep { kokoro.wake() } else { kokoro.warm(voice: settings.voice) }
        Task {
            // The voice may be waking up; it answers sooner than the Apple voice would be worth.
            for _ in 0..<75 where settings.engine == .kokoro && kokoro.status != .ready && id == talkID {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let from = Date()
            await ears.warmUp()
            guard id == talkID else { return }
            Log.write("talk: ready (recogniser \(String(format: "%.1f", Date().timeIntervalSince(from))) s)")
            isReady = true
            guard flow.phase == .listening else { return }
            say("Ready.")
            show("Listening")
        }
        Log.write("talk: on")
    }

    /// Ends the conversation: microphone, recogniser and Claude all go.
    /// `call`: another app has the microphone now; a play/pause press could mute it, so paused media stays paused.
    func end(_ why: String? = nil, call: Bool = false) {
        guard isOn else { return }
        isOn = false
        talkID += 1
        waits += 1
        source?.stop()
        source = nil
        ears?.close()
        ears = nil
        brain.stop()
        work.stop()
        newsTimer?.invalidate()
        newsTimer = nil
        news = []
        lines = []
        voice.end()
        reader.endTalk(resumeMedia: !call)
        idleTimer?.invalidate()
        idleTimer = nil
        observers.forEach { $0.removeObserver($1) }
        observers = []
        flow = TalkFlow()
        pill.hide()
        Log.write("talk: off\(why.map { " (\($0))" } ?? "")")
        if let why { reader.flash(why) }
        onChange?()
    }

    /// Earshot is quitting.
    func quit() {
        brain.stop(now: true)
        end()
    }

    private func watch() {
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Waiting quietly for a task is still a conversation (a task's own time is limited).
                if self.work.now != nil, self.flow.phase == .listening { self.lastActive = Date() }
                let quiet = Date().timeIntervalSince(self.lastActive)
                // Whatever went wrong, the microphone doesn't stay on.
                if quiet > Self.longestQuiet * 2 { self.end("The voice conversation ended"); return }
                guard !self.voice.isSpeaking else { return }
                if self.flow.phase == .thinking {
                    guard quiet > Self.longestThought else { return }
                    Log.write("talk: no answer from claude")
                    self.take(.hush)
                    self.say("Claude isn't answering. Try again.")
                } else if quiet > Self.longestQuiet { self.hangUp() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        idleTimer = t
        let lock = DistributedNotificationCenter.default(), power = NSWorkspace.shared.notificationCenter
        for (center, name) in [(lock as NotificationCenter, Notification.Name("com.apple.screenIsLocked")), (power, NSWorkspace.willSleepNotification)] {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.end("The screen was locked") }
            }))
        }
    }

    /// Says so first: nobody may be looking.
    private func hangUp(saying words: String = "Hanging up.") {
        guard !hangingUp else { return }
        hangingUp = true
        // A reply, or one held because of a sound, is over.
        _ = flow.on(.hush)
        brain.interrupt()
        voice.drop()
        say(words)
        // Whatever becomes of the voice, the microphone doesn't stay on.
        let id = talkID
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in if self?.talkID == id { self?.end() } }
    }

    // MARK: What happens

    private func heard(_ e: TalkHeard) {
        guard !hangingUp else { return }
        switch e {
        case .sound: take(.sound)
        case .partial(let text):
            lastActive = Date()
            line = text
            take(.partial(text))
        case .final(let text, let timing):
            turn = Turn(timing: timing, chars: text.count, sent: Date())
            if SpokenTurn(text) != .say { Log.write("talk: heard \(SpokenTurn(text)), \(text.count) chars") }
            line = text
            defer { cutNews = false; cutVoice = false }
            if TalkTask.isStop(text), work.now != nil || !news.isEmpty || cutNews {
                // An answer cut off: that's what was meant. “Stop it” over any other speech only means quiet, too.
                if cutNews || cutVoice && SpokenTurn(text) == .hush {
                    take(.forget(note: ""))
                    brain.forget()
                } else { stopTask() }
                return
            }
            take(.final(text))
            if SpokenTurn(text) == .hush { brain.forget() }
        case .missed:
            take(.final(""))
            if flow.phase == .listening { say("Sorry, say that again.") }
        case .failed(let why):
            Log.write("talk: the recogniser failed: \(why)")
            end("Speech recognition stopped working")
        }
    }

    private func claude(_ e: TalkBrain.Event) {
        switch e {
        case .text(let more):
            reply += more
            cutter.add(more).forEach(sentence)
        case .tool(TalkTools.handOff): handOver()
        case .tool:
            handed = 0
            stopWork()
        case .ended:
            cutter.finish().forEach(sentence)
            noteReply()
            take(.replyEnded)
        case .failed(let why):
            cutter = SentenceCutter()
            take(.replyEnded)
            if why.isEmpty { say("Sorry, I lost that. Say it again.") } else {
                // Such as a limit reached: said aloud, then there's nothing more to talk to.
                hangUp(saying: String(why.prefix(200)))
            }
        case .paidUsage:
            noPlan()
        }
    }

    /// Talking is on the plan only; it never spends money.
    private func noPlan() { end("Talking needs Claude signed in with a plan that isn't used up") }

    private func noteReply() {
        if !reply.isEmpty { lines.append(.init(.claude, reply)) }
        reply = ""
        lines = lines.suffix(12)
    }

    // MARK: Tasks

    /// Claude took what was just said for a task. Only the user's own words go along, so
    /// whatever an earlier task found can't write the next one.
    private func handOver() {
        guard handed != sends, let i = lines.lastIndex(where: { $0.from == .user }) else { return }
        let words = lines[i].text
        handed = sends
        guard work.add(.init(words: words, message: TalkTask.message(words, before: Array(lines[..<i])))) else {
            tell(["There are too many tasks waiting. Ask again when one is done."], note: "[The last task was not taken: too many wait.]\n")
            return
        }
        showPhase()
    }

    private func stopTask() {
        take(.forget(note: "[The user stopped the work session's task.]\n"))
        brain.forget()
        stopWork()
        tell(["Stopped."], note: "")
        showPhase()
    }

    /// The task, the ones waiting, and answers not read yet; Claude still learns what those were.
    private func stopWork() {
        work.stop()
        let notes = news.map(\.note).joined()
        news = []
        if !notes.isEmpty { news.append(([], notes)) }
    }

    private func worked(_ e: TalkWork.Event) {
        switch e {
        case .finished(let task, let reply):
            let sentences = TalkTask.spoken(reply)
            Log.write("talk work: says \(Log.quote(sentences.joined(separator: " "), 400))")
            tell(sentences.isEmpty ? ["The task is done, but it came back empty."] : sentences, note: TalkTask.note(task.words, reply: reply))
        case .failed(let task, let why):
            tell(["That task didn't work out: \(why.prefix(120))."], note: "[The work session's task “\(task.words.prefix(200))” failed.]\n")
        case .paidUsage: noPlan()
        }
        showPhase()
    }

    /// Said once there's a pause, so it never talks over anyone.
    private func tell(_ sentences: [String], note: String) {
        guard isOn, !hangingUp else { return }
        news.append((sentences, note))
        guard newsTimer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.flow.isFree, !self.voice.isSpeaking, !self.hangingUp,
                      Date().timeIntervalSince(self.lastActive) > Self.newsPause else { return }
                let first = self.news.removeFirst()
                if self.news.isEmpty { self.newsTimer?.invalidate(); self.newsTimer = nil }
                guard !first.sentences.isEmpty else { self.take(.announce([], note: first.note)); return }
                self.lastActive = Date()
                self.readingNews = true
                self.turn = nil
                self.line = first.sentences.joined(separator: " ")
                self.lines.append(.init(.work, self.line))
                self.take(.announce(first.sentences, note: first.note))
            }
        }
        RunLoop.main.add(t, forMode: .common)
        newsTimer = t
    }

    private func sentence(_ text: String) {
        if turn?.first == nil { turn?.first = Date() }
        take(.sentence(text))
    }

    private func take(_ event: TalkFlow.Event) {
        guard isOn else { return }
        let before = flow.phase
        for act in flow.on(event) { carryOut(act) }
        guard isOn else { return }
        if flow.phase != before { onChange?() }
        minePlaying()
        showPhase()
    }

    private func carryOut(_ act: TalkFlow.Act) {
        switch act {
        case .holdVoice: voice.hold()
        case .resumeVoice: voice.resume()
        case .dropReply:
            cutVoice = true
            cutNews = readingNews
            readingNews = false
            brain.interrupt()
            voice.drop()
            cutter = SentenceCutter()
            noteReply()
            Log.write("talk: interrupted")
        case .speak(let text): voice.speak(text)
        case .send(let text):
            lastActive = Date()
            // The words alone, without the app's own notes.
            lines.append(.init(.user, flow.lastSaid))
            let busy = work.now.map { "[The work session is busy with “\($0.words.prefix(200))”\(work.waiting.isEmpty ? "" : ", and \(work.waiting.count) more wait").]" }
            let ready = news.contains { !$0.sentences.isEmpty } ? "[A task is finished; its answer is about to be read to the user. Don't hand it over again.]\n" : ""
            sends += 1
            brain.say(ready + (busy ?? "[The work session has no task running.]") + "\n" + text)
        case .waitForMore:
            waits += 1
            let mine = waits
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.restWait) { [weak self] in
                if self?.waits == mine { self?.take(.waited) }
            }
        case .hangUp: hangUp(saying: work.now == nil ? "Hanging up." : "Hanging up, and stopping the task.")
        }
    }

    private func say(_ text: String) {
        voice.speak(text)
        minePlaying()
    }

    /// With the voice on speakers, listening would only hear that.
    private func minePlaying() {
        ears?.setDeaf(!voice.isPrivate && !testPrivate && voice.isSpeaking && !voice.isHeld)
    }

    private func voiceEmpty() {
        lastActive = Date()
        readingNews = false
        if hangingUp { end(); return }
        take(.voiceEmpty)
    }

    /// Stops the reply (Esc).
    func hush() {
        take(.hush)
        brain.forget()
    }

    // MARK: How fast

    private struct Turn { var timing: TalkTiming; var chars: Int; var sent: Date; var first: Date? }
    private var turn: Turn?

    private func replyHeard() {
        guard let t = turn, let first = t.first else { return }
        turn = nil
        func s(_ a: Date, _ b: Date) -> String { String(format: "%.2f", b.timeIntervalSince(a)) }
        let now = Date()
        Log.write("talk: answered \(s(t.timing.lastSound, now)) s after the last word of \(t.chars) chars (quiet \(String(format: "%.2f", t.timing.pause)), "
            + "words \(String(format: "%.2f", t.timing.wrote)), Claude's first sentence \(s(t.sent, first)), voice \(s(first, now)))")
    }

    // MARK: On screen

    private func showPhase() {
        switch flow.phase {
        case .listening: show(voice.isSpeaking ? pill.text : work.now.map { "Listening. Working on: \($0.words)" } ?? "Listening")
        case .hearing: show(line.isEmpty ? "Listening" : line)
        case .thinking, .speaking: show(line)
        }
    }

    private func show(_ text: String) { pill.show(flow.phase, text) }

    // MARK: Tests

    private var testPrivate = false

    #if TEST_COMMANDS
    func runTest(_ script: String) {
        let files = TalkFiles()
        source = files
        testPrivate = !script.contains("speakers")
        begin()
        Task {
            func until(_ limit: Double, _ done: () -> Bool) async -> Bool {
                let stop = Date().addingTimeInterval(limit)
                while !done(), Date() < stop { try? await Task.sleep(nanoseconds: 10_000_000) }
                return done()
            }
            _ = await until(20) { self.isReady && !self.voice.isSpeaking }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for step in script.components(separatedBy: "|") {
                let p = step.split(separator: ":", maxSplits: 1).map(String.init), value = p.count > 1 ? p[1] : ""
                Log.write("talk-test: \(step.components(separatedBy: "/").last ?? step) (phase \(flow.phase.rawValue), on \(isOn))")
                switch p[0] {
                case "say":
                    files.play(value)
                    _ = await until(3) { self.flow.phase == .hearing }
                case "until":
                    if !(await until(30) { self.flow.phase.rawValue == value }) { Log.write("talk-test: NEVER \(value)") }
                case "wait": try? await Task.sleep(nanoseconds: UInt64((Double(value) ?? 1) * 1e9))
                case "esc": hush()
                case "untilnews": if !(await until(240) { self.work.now == nil && self.flow.phase == .speaking }) { Log.write("talk-test: NEVER any news") }
                case "do": if let action = ReadAction(rawValue: value) { AppDelegate.shared.perform(action) }
                case "stopreader": reader.stop()
                case "killclaude": brain.testKill()
                case "end": end()
                default: break
                }
            }
            Log.write("talk-test: done (on \(isOn))")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            exit(0)
        }
    }

    func saveShots(to folder: URL) {
        for (phase, text) in [(TalkFlow.Phase.listening, "Listening"), (.hearing, "Can you check why the build is failing on the"),
                              (.thinking, "Can you check why the build is failing on the dev branch, and tell me what I should do about it before the release?"),
                              (.speaking, "What's the difference between a thread and a process?")] {
            pill.save(phase, text, to: folder.appendingPathComponent("talk-\(phase.rawValue).png"))
        }
    }
    #endif
}
