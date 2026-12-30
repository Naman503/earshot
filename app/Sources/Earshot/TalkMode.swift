import AppKit
import AVFoundation
import Combine
import EarshotCore

/// A hands-free voice conversation with Claude: the microphone (`TalkMic`), macOS's
/// recogniser (`TalkEars`), Claude (`TalkBrain`), a second Claude for tasks (`TalkWork`)
/// and Earshot's voice (`TalkVoice`), with `TalkFlow` deciding whose turn it is. All of it exists only while a conversation is on.
@MainActor
final class TalkMode {
    /// On, off, or whether there's something for Esc to stop.
    var onChange: (() -> Void)?
    private(set) var isOn = false
    var canHush: Bool { flow.phase == .speaking || flow.phase == .thinking || outgoing != nil }

    private let reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings
    private let voice: TalkVoice, brain = TalkBrain(), work = TalkWork(), pill: TalkPill, confirm = ChatConfirm()
    private let summarizer: ReplySummarizer
    let history = TalkHistory()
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
    /// `heard`: once it was read to its end, without a word from the user.
    private struct News { var sentences: [String]; var note: String; var isShown = false; var heard: (() -> Void)? }
    /// Words on their way to a chat, until they're sent. Any word from the user before that cancels it.
    private struct Outgoing {
        let id = UUID(), words: String, before: [String], found: Bool, ticket = ChatBox.Ticket()
        var chat: ChatBox.Chat?
        var text: String { TalkChat.message(words, before: before) }
    }
    private var outgoing: Outgoing? { didSet { if (outgoing == nil) != (oldValue == nil) { onChange?() } } }
    /// What the user said last and before that, without what went to a chat or was called back; and whether findings ever went along.
    private var current = "", earlier: [String] = [], withFindings = false
    /// This turn called a message back.
    private var calledBack = false, callingBack = false
    /// Since when a chat has been working on something, and its name.
    private var awaited: (since: Date, name: String)?
    private var afterReading: (() -> Void)?
    /// What the work session has to say, once nobody is speaking.
    private var news: [News] = [], newsTimer: Timer?
    /// An answer is being read, and whether this turn cut into that, or into any speech.
    private var readingNews = false, cutNews = false, cutVoice = false
    /// Goes up with everything sent; each can be handed over once.
    private var sends = 0, handed = 0
    private var settingWatch: AnyCancellable?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// Ends by itself after this long without a word from either side.
    private static let longestQuiet: TimeInterval = 120
    /// Without a first word from Claude.
    private static let longestThought: TimeInterval = 40
    /// How long to wait for a chat's answer.
    private static let longestChat: TimeInterval = 1800
    /// How much of that a quiet conversation stays on for.
    private static let longestWait: TimeInterval = 600
    /// Quiet before the work session's answer is read.
    private static let newsPause: TimeInterval = 0.8
    /// After a half sentence, how long to wait for the rest.
    private static let restWait: TimeInterval = 1.2

    init(reader: Reader, audio: AudioOutput, kokoro: KokoroEngine, settings: Settings, summarizer: ReplySummarizer) {
        self.summarizer = summarizer
        self.reader = reader
        self.audio = audio
        self.kokoro = kokoro
        self.settings = settings
        pill = TalkPill(history: history, settings: settings)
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
        settingWatch = settings.$talkSends.dropFirst().sink { [weak self] on in if !on, self?.testSends == false { self?.cancelSending() } }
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
        current = ""
        earlier = []
        calledBack = false
        callingBack = false
        withFindings = false
        awaited = nil
        reply = ""
        news = []
        readingNews = false
        cutNews = false
        cutVoice = false
        lastActive = Date()
        history.begin()
        reader.beginTalk()
        guard voice.begin() else { end("Connect headphones to talk"); return }
        brain.chat = settings.talkSends || testSends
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
        noteReply()
        if let why { history.add(.step, why) }
        talkID += 1
        waits += 1
        source?.stop()
        source = nil
        ears?.close()
        ears = nil
        brain.stop()
        work.stop()
        _ = outgoing?.ticket.cancel()
        outgoing = nil
        awaited = nil
        afterReading = nil
        confirm.close(false)
        newsTimer?.invalidate()
        newsTimer = nil
        news = []
        lines = []
        history.refresh()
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
                let awaiting = self.awaited.map { Date().timeIntervalSince($0.since) < Self.longestWait } ?? false
                if self.work.now != nil || awaiting, self.flow.phase == .listening { self.lastActive = Date() }
                let quiet = Date().timeIntervalSince(self.lastActive)
                // Whatever went wrong, the microphone doesn't stay on.
                if quiet > Self.longestQuiet * 2 { self.end("The voice conversation ended"); return }
                guard !self.voice.isSpeaking else { return }
                if self.flow.phase == .thinking {
                    guard quiet > Self.longestThought else { return }
                    Log.write("talk: no answer from claude")
                    self.take(.hush)
                    self.say("Claude isn't answering. Try again.")
                } else if quiet > Self.longestQuiet { self.hangUp(saying: self.awaited.map { "\($0.name) is still working. Hanging up." } ?? "Hanging up.") }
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
        _ = outgoing?.ticket.cancel()
        outgoing = nil
        confirm.close(false)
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
        case .sound:
            outgoing?.ticket.hold(true)
            take(.sound)
        case .partial(let text):
            lastActive = Date()
            line = text
            if !confirm.isAsking, SpokenTurn(text) != .nothing { callBack() }
            take(.partial(text))
        case .final(let text, let timing):
            turn = Turn(timing: timing, chars: text.count, sent: Date())
            if SpokenTurn(text) != .say { Log.write("talk: heard \(SpokenTurn(text)), \(text.count) chars") }
            line = text
            defer { cutNews = false; cutVoice = false; calledBack = false }
            // (A spoken yes isn't enough for the window, but doesn't close it either.)
            if SpokenTurn(text) != .nothing, !(confirm.isAsking && TalkChat.isAgreeing(text)) { callBack() }
            outgoing?.ticket.hold(false)
            if calledBack, TalkTask.isStop(text) || SpokenTurn(text) == .hush {
                take(.forget(note: ""))
                brain.forget()
                return
            }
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
            if !confirm.isAsking { callBack() }
            outgoing?.ticket.hold(false)
            calledBack = false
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
            history.live = reply
            cutter.add(more).forEach(sentence)
        case .tool(TalkTools.handOff): handOver()
        case .tool(TalkTools.chat): sendToChat()
        case .tool:
            handed = 0
            cancelSending()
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
        if !reply.isEmpty {
            lines.append(.init(.claude, reply))
            history.add(.claude, reply)
        }
        reply = ""
        history.live = ""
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
        if !notes.isEmpty { news.append(News(sentences: [], note: notes)) }
    }

    private func worked(_ e: TalkWork.Event) {
        switch e {
        case .finished(let task, let reply):
            let sentences = TalkTask.spoken(reply)
            Log.write("talk work: says \(Log.quote(sentences.joined(separator: " "), 400))")
            history.add(.found, TalkTask.shown(reply))
            tell(sentences.isEmpty ? ["The task is done, but it came back empty."] : sentences, note: TalkTask.note(task.words, reply: reply), isShown: !sentences.isEmpty)
        case .began: history.add(.step, "A second Claude is looking; it can only read")
        case .step(let what): history.add(.step, what)
        case .failed(let task, let why):
            tell(["That task didn't work out: \(why.prefix(120))."], note: "[The work session's task “\(task.words.prefix(200))” failed.]\n")
        case .paidUsage: noPlan()
        }
        showPhase()
    }

    // MARK: The chat on screen

    /// How long after its name was said the words really go; a word from the user stops them.
    private static let secondThoughts: TimeInterval = 1.2

    private var maySend: Bool { settings.talkSends || testSends }

    private func sendToChat() {
        guard brain.chat, handed != sends, !current.isEmpty else { return }
        handed = sends
        guard maySend else {
            tell(["Sending to chats is switched off in Settings."], note: "[That was not sent.]\n")
            return
        }
        guard outgoing == nil else {
            tell(["Something is still on its way to a chat. Ask again in a moment."], note: "[That was not sent: another message is on its way.]\n")
            return
        }
        let new = Outgoing(words: current, before: earlier, found: withFindings)
        outgoing = new
        current = ""
        earlier = []
        Log.write("talk chat: \(Log.quote(new.text, 120))")
        Task {
            let found = await Self.offMain { try ChatBox.open() }
            guard outgoing?.id == new.id else { return }
            switch found {
            case .failure(let p): notSent(p.words, new)
            case .success(let chat):
                outgoing?.chat = chat
                let name = SessionTranscript.shortName(chat.title, words: 6)
                Log.write("talk chat: \(chat.id), \(chat.mode), \(Log.quote(chat.title))")
                if TalkChat.needsTypedYes(new.text, mode: chat.mode, last: chat.last, found: new.found) {
                    confirm.ask(new.text, title: chat.title) { [weak self] yes in
                        guard let self, self.outgoing?.id == new.id else { return }
                        Log.write("talk chat: typed yes: \(yes)")
                        if yes { self.send(new.id) } else { self.notSent("Not sent.") }
                    }
                    tell(["That needs your typed yes before it goes to \(name)."], note: "[It waits for the user to type yes on screen. A spoken yes doesn't count.]\n")
                } else {
                    tell(["Sending it to \(name)."], note: "") { [weak self] in
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.secondThoughts) { self?.sendUnlessSpeaking(new.id) }
                    }
                }
            }
        }
    }

    /// A sound may still turn out to be words.
    private func sendUnlessSpeaking(_ id: UUID, tries: Int = 0) {
        guard outgoing?.id == id else { return }
        guard flow.phase != .hearing else {
            guard tries < 20 else { cancelSending(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.sendUnlessSpeaking(id, tries: tries + 1) }
            return
        }
        send(id)
    }

    private func send(_ id: UUID) {
        guard let out = outgoing, out.id == id, let chat = out.chat else { return }
        guard maySend else { cancelSending(); return }
        if flow.phase == .hearing { out.ticket.hold(true) }
        let call = talkID, text = out.text
        Task {
            let sent = await Self.offMain { try ChatBox.send(text, to: chat, out.ticket) }
            // (Called back, or the conversation is over: that was said already.)
            guard call == talkID, outgoing?.id == id else { return }
            guard case .success(var end) = sent else {
                if case .failure(let p) = sent { notSent(p.words, out) }
                return
            }
            outgoing = nil
            let name = SessionTranscript.shortName(chat.title, words: 6)
            let since = Date()
            awaited = (since, name)
            defer { if call == talkID, awaited?.since == since { awaited = nil } }
            var arrived = false, answer = TalkChat.Answer(to: text)
            let began = Date()
            while call == talkID, Date().timeIntervalSince(began) < Self.longestChat {
                try? await Task.sleep(nanoseconds: arrived ? 2_000_000_000 : 400_000_000)
                // Only what's new since the last look, a line at a time.
                (answer, end) = await Task.detached { [answer, end] in
                    let more = ChatBox.added(to: chat.transcript, since: end)
                    var next = answer
                    next.add(more)
                    return (next, end + UInt64(more.count))
                }.value
                guard call == talkID else { return }
                if answer.arrived, !arrived {
                    arrived = true
                    Log.write("talk chat: arrived after \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
                    tell(["Sent."], note: "[The user's words were sent to the chat “\(TalkTask.inert(chat.title))”, which is working on it.]\n")
                }
                if let reply = answer.reply {
                    await answered(name, text, reply)
                    return
                }
                if !arrived, Date().timeIntervalSince(began) > 10 {
                    Log.write("talk chat: never saw it arrive")
                    tell(["I pressed Send, but I can't see it in \(name). Have a look there."], note: "[It isn't certain that the message arrived in the chat.]\n")
                    return
                }
            }
        }
    }

    private func answered(_ name: String, _ words: String, _ reply: String) async {
        let call = talkID
        Log.write("talk chat: answered, \(reply.count) chars")
        var short = TalkTask.spoken(SessionTranscript.speakable(reply))
        if reply.count > 500, let s = await summarizer.summarize(.init(id: "talk-\(reply.hashValue)", text: reply)) {
            short = TalkTask.spoken(s.text, most: 5)
        }
        guard call == talkID else { return }
        history.add(.step, "\(name) answered")
        history.add(.found, TalkTask.shown(reply))
        tell(["\(name) answered."] + short, note: TalkTask.note(words, reply: reply, by: "chat on screen"), isShown: true)
    }

    /// `out`: it could still be sent later (“try again”), so those words count as said before.
    private func notSent(_ why: String, _ out: Outgoing? = nil) {
        outgoing = nil
        if let out { earlier = out.before + [out.words] + earlier }
        Log.write("talk chat: not sent: \(Log.quote(why, 120))")
        tell([why], note: "[The user's words were not sent to the chat.]\n")
    }

    /// The user said something, or pressed Esc, before it went out.
    private func cancelSending() {
        // Too late once Send was pressed; then it says so.
        guard let out = outgoing, out.ticket.cancel() else { return }
        afterReading = nil
        confirm.close(false)
        if outgoing != nil { notSent("Not sent.") }
    }

    /// The same, by speaking: those words aren't a request to go along with the next one.
    private func callBack() {
        guard outgoing != nil else { return }
        calledBack = true
        cancelSending()
    }

    private nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async -> Result<T, ChatBox.Problem> {
        await Task.detached(priority: .userInitiated) {
            do { return .success(try work()) } catch { return .failure(error as? ChatBox.Problem ?? .init("Something went wrong with that chat.")) }
        }.value
    }

    /// Said once there's a pause, so it never talks over anyone.
    private func tell(_ sentences: [String], note: String, isShown: Bool = false, heard: (() -> Void)? = nil) {
        guard isOn, !hangingUp else { return }
        news.append(News(sentences: sentences, note: note, isShown: isShown, heard: heard))
        guard newsTimer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.flow.isFree, !self.voice.isSpeaking, !self.hangingUp,
                      Date().timeIntervalSince(self.lastActive) > Self.newsPause else { return }
                guard !self.news.isEmpty else { self.newsTimer?.invalidate(); self.newsTimer = nil; return }
                let first = self.news.removeFirst()
                if self.news.isEmpty { self.newsTimer?.invalidate(); self.newsTimer = nil }
                guard !first.sentences.isEmpty else { self.take(.announce([], note: first.note)); return }
                self.lastActive = Date()
                self.readingNews = true
                self.afterReading = first.heard
                self.turn = nil
                self.line = first.sentences.joined(separator: " ")
                self.lines.append(.init(.work, self.line))
                if !first.isShown { self.history.add(.step, self.line) }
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
            afterReading = nil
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
            history.add(.you, flow.lastSaid)
            if !current.isEmpty { earlier = (earlier + [current]).suffix(4) }
            current = flow.lastSaid
            if calledBack { callingBack = true } else if callingBack { earlier = []; callingBack = false }
            // (Claude remembers them for the rest of the call.)
            withFindings = withFindings || TalkTask.hasFindings(text)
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
        let then = afterReading
        afterReading = nil
        guard let then else { return }
        // The chat's name wasn't heard: then nothing goes there.
        if voice.missedSome { cancelSending() } else { then() }
    }

    /// Stops the reply (Esc).
    func hush() {
        Log.write("talk: hushed")
        cancelSending()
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

    private var testPrivate = false, testSends = false

    #if TEST_COMMANDS
    func runTest(_ script: String) {
        let files = TalkFiles()
        source = files
        testPrivate = !script.contains("speakers")
        // "chat:<folder>": a stand-in for Claude in the test browser, with its records in that folder.
        if let folder = script.components(separatedBy: "|").first(where: { $0.hasPrefix("chat:") })?.dropFirst(5) {
            let root = URL(fileURLWithPath: String(folder))
            ChatBox.place = .init(bundle: "com.google.chrome.for.testing", host: nil, records: root.appendingPathComponent("records"), transcripts: root.appendingPathComponent("transcripts"))
            testSends = true
        }
        // "keep:<folder>": keeps the conversation there.
        if let folder = script.components(separatedBy: "|").first(where: { $0.hasPrefix("keep:") })?.dropFirst(5) { history.folder = URL(fileURLWithPath: String(folder)) }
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
                case "typeyes": confirm.close(true)
                case "deleteall": history.deleteAll()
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
        history.folder = folder.appendingPathComponent("conversations")
        history.begin()
        history.add(.you, "What's going on with the build?")
        history.add(.claude, "I'll have someone look.")
        history.add(.step, "Looking into: what's going on with the build")
        history.add(.step, "Reading ci.yml")
        history.add(.step, "Searching the files for “swift build”")
        history.add(.found, "The last build passed. It took four minutes.\n\nIn short: everything is fine.")
        history.add(.you, "Good. And what's the difference between a thread and a process?")
        history.live = "A process has its own memory. Threads share"
        for (phase, text) in [(TalkFlow.Phase.listening, "Listening"), (.hearing, "Can you check why the build is failing on the"),
                              (.thinking, "Can you check why the build is failing on the dev branch, and tell me what I should do about it before the release?"),
                              (.speaking, "What's the difference between a thread and a process?")] {
            pill.save(phase, text, to: folder.appendingPathComponent("talk-\(phase.rawValue).png"))
        }
    }
    #endif
}
