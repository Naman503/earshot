import WebKit
import AppKit
import AVFoundation
import Combine
import ScreenCaptureKit
import EarshotCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static private(set) var shared: AppDelegate!

    let settings = Settings.shared
    let audio = AudioOutput()
    let kokoro = KokoroEngine()
    let grabber = TextGrabber()
    let hotKeys = HotKeys()
    let trackpad = Trackpad()
    let dockSwipes = DockSwipeWatcher()
    private(set) var reader: Reader!
    private(set) var announcer: Announcer!
    let notifications = NotificationWatcher()
    private(set) var pageWatcher: PageWatcher!
    private var autoReadNudge: AutoReadNudge?
    private var readyCard: ReadyCard!
    private var lastCard: [String: Date] = [:]
    private var heldInCall: Set<String> = []
    private var cardGap: [String: TimeInterval] = [:]
    private let speakerCard = SpeakerCard()
    private let summaryPill = SummaryPill()
    private let replySummarizer = ReplySummarizer()
    private(set) var sessionWatcher: SessionWatcher!
    private(set) var listeningQueue: ListeningQueue!
    private(set) var insights: InsightsStore!
    private var lastCue: [String: Date] = [:]
    private(set) var talk: TalkMode!
    private var testWatcher: PageWatcher?
    private var holdKeys: HoldKeys!
    private var hud: HUD!
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var bag = Set<AnyCancellable>()

    /// A second copy started for a silent test (`open -n … --args --follow-test=…`).
    /// It must not react to taps, keys or notifications: once a test copy and
    /// the real one both started reading and ducking, their two audio taps fed
    /// each other and hung coreaudiod for the whole Mac.
    static let isSecondCopy = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count > 1

    /// Keeps macOS from napping Earshot between readings: a napped menu bar
    /// app answers taps, keys and notifications seconds late (the log showed
    /// the main loop held up 0.3–13 s while nothing was being read).
    private var napGuard: NSObjectProtocol?

    func applicationDidFinishLaunching(_ note: Notification) {
        Self.shared = self
        if !Log.keepsText { try? FileManager.default.removeItem(at: Log.lastRead) }  // left by an earlier run
        napGuard = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Answer taps, keys and notifications at once")
        reader = Reader(settings: settings, audio: audio, kokoro: kokoro)
        insights = InsightsStore(saving: !Self.isSecondCopy)
        reader.insights = insights
        hud = HUD(reader: reader, settings: settings)
        talk = TalkMode(reader: reader, audio: audio, kokoro: kokoro, settings: settings, summarizer: replySummarizer)
        talk.onChange = { [weak self] in
            guard let self else { return }
            self.showWhatsOn(self.reader.state)
        }
        announcer = Announcer(settings: settings, reader: reader)
        notifications.onBanner = { [weak self] in self?.announcer.handle($0) }
        pageWatcher = PageWatcher(settings: settings, reader: reader, grabber: grabber)
        listeningQueue = ListeningQueue(reader: reader, persist: !Self.isSecondCopy)
        sessionWatcher = SessionWatcher()
        sessionWatcher.onFinished = { [weak self] in self?.sessionFinished($0) }
        sessionWatcher.onResumed = { [weak self] in
            self?.listeningQueue.remove(session: $0)
        }
        holdKeys = HoldKeys(settings: settings, reader: reader)
        if !Self.isSecondCopy {
            holdKeys.start()
        }
        HotKeys.onRelease = { [weak self] action in
            if action == .boost { self?.boostReleased() }
        }
        Log.write("launch \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "") accessibility=\(AXIsProcessTrusted()) keys=\(CGPreflightListenEventAccess())")
        if Self.isSecondCopy { Log.write("second copy: test mode, ignoring taps, keys and notifications") }
        watchForStalls()
        if !Self.isSecondCopy { dockSwipes.start() }
        // A swipe that switched desktops can register as a tap a moment before
        // the switch: if reading started from a gesture just now, undo it.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastSpaceChange = Date()
                if Date().timeIntervalSince(self.lastGesture) < 1, self.reader.isActive {
                    Log.write("gesture: reading stopped — that was a desktop swipe")
                    self.reader.stop()
                }
            }
        }
        // Free the voice's memory after a while without reading, if chosen.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.reader.isActive || self.talk.isOn { self.lastReading = Date(); return }
                guard self.settings.sleepVoiceWhenIdle, self.kokoro.status == .ready,
                      Date().timeIntervalSince(self.lastReading) > Double(self.settings.sleepVoiceAfterMinutes) * 60 else { return }
                self.kokoro.sleep()
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // How many finished replies are waiting in the listening queue.
        listeningQueue.$items.receive(on: DispatchQueue.main).sink { [weak self] items in
            let n = items.filter { !$0.heard }.count
            self?.statusItem.button?.title = n > 0 ? " \(n)" : ""
            self?.statusItem.button?.imagePosition = n > 0 ? .imageLeading : .imageOnly
        }.store(in: &bag)
        statusItem.button?.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "Earshot")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        autoReadNudge = AutoReadNudge(watcher: pageWatcher) { [weak self] in self?.statusItem.button?.window?.frame }
        reader.onInCall = { [weak self] retry in
            guard let self, !Self.isSecondCopy else { return }
            self.speakerCard.showInCall(near: NSEvent.mouseLocation, readAnyway: retry)
        }
        if !Self.isSecondCopy {
            CallWatch.shared.start()
            CallWatch.shared.onEnd.append { [weak self] in self?.callEnded() }
            CallWatch.shared.onStart.append { [weak self] in self?.talk.end("A call started", call: true) }
        }
        reader.onNoOutput = { [weak self] retry in
            guard let self, !Self.isSecondCopy || self.debugSpeakerTest else { return }
            self.speakerCard.show(near: NSEvent.mouseLocation, readAnyway: retry)
        }
        readyCard = ReadyCard(settings: settings, anchor: { [weak self] in self?.statusItem.button?.window?.frame },
                              play: { [weak self] in self?.listeningQueue.playOrSkip() })

        kokoro.start()
        // Offer the "Earshot Phone" input for RustDesk (retried when reading starts, if
        // Earshot has no audio process yet).
        if !Self.isSecondCopy { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { PhoneMode.ensureDevice() } }
        if !Self.isSecondCopy { startPhoneLink() }
        HotKeys.onAction = { [weak self] action in
            guard let self else { return }
            if [.smartRead, .paragraph, .sentence, .fromHere, .section, .visible, .selection, .window, .clipboard, .readAgain, .summarize].contains(action) {
                self.kokoro.warm(voice: self.settings.voice)
            }
            self.perform(action)
        }
        // A tap that will read (once the double-tap wait is over): wake the
        // earbuds now, 0.3 s sooner. Let go again soon if it turns out to be
        // a double or triple tap.
        trackpad.onFirstTap = { [weak self] fingers in
            guard let self, self.settings.gesturesEnabled,
                  let action = self.settings.gestures[TrackpadTap(fingers: fingers, taps: 1)],
                  [.smartRead, .fromHere, .section, .visible, .window, .summarize].contains(action) else { return }
            self.reader.prepareOutput()
            // Find the text now, during the wait for a possible second tap
            // (0.3 s), instead of after it. Reading only AX text shows nothing;
            // if it turns out to be a double tap, the result is simply unused.
            let unit: GrabUnit? = switch action {
            case .smartRead: .paragraph
            case .fromHere: .fromHere
            case .section: .section
            case .visible: .visible
            case .window: .window
            default: nil
            }
            if let unit, AXIsProcessTrusted() {
                let point = Trackpad.tapPoint ?? TextGrabber.pointer, grabber = self.grabber
                let task = Task.detached { await grabber.grab(unit, at: point) }
                self.earlyGrab = (unit, point, Date(), task)
                // And have the voice start on its first sentence.
                Task { @MainActor [weak self] in
                    // Not if the tap was already taken up (an instant tap reads
                    // this same text itself).
                    guard let self, var grab = await task.value, self.earlyGrab?.task == task else { return }
                    self.reachOut(&grab, unit)
                    self.reader.prefetchFirst(grab.text)
                }
            }
        }
        trackpad.onGesture = { [weak self] g in
            // Text looked for since the first tap that this gesture didn't use
            // (a double tap to stop): don't go on to read the screen for it.
            defer { self?.dropEarlyGrab() }
            guard let self, self.settings.gesturesEnabled, let action = self.settings.gestures[g], action != .none else { return }
            // A desktop switch (four-finger swipe) right around it: it was a swipe.
            if self.dockSwipes.swipingNow {
                Log.write("gesture: \(g.label) ignored (desktop swipe)")
                return
            }
            if Date().timeIntervalSince(self.lastSpaceChange) < 1 {
                Log.write("gesture: \(g.label) ignored (desktop switch)")
                return
            }
            self.lastGesture = Date()
            Log.write("gesture: \(g.label) → \(action.rawValue)")
            if action != .stop, action != .pauseResume { self.kokoro.warm(voice: self.settings.voice) }
            // While a notification asks "Read it?", a reading tap means yes.
            if self.announcer.isAsking, self.settings.tapAnswersPrompt,
               [.paragraph, .smartRead, .readNotification].contains(action) {
                self.announcer.readLatestOrAnswer()
                return
            }
            // A tap on selected text reads exactly the selection.
            if self.settings.tapReadsSelection, [.paragraph, .sentence, .section, .fromHere, .smartRead].contains(action),
               let sel = self.grabber.selection(near: Trackpad.tapPoint ?? TextGrabber.pointer) {
                Log.write("gesture: reading the selection (\(sel.text.count) chars)")
                self.start(sel)
                return
            }
            // Where the fingers tapped, even if the Mac was slow to say so and the
            // pointer has moved on since.
            self.tappedAt = Trackpad.tapPoint
            self.perform(action)
            self.tappedAt = nil
        }

        if !Self.isSecondCopy {
            settings.$shortcuts.sink { [weak self] in self?.hotKeys.register($0) }.store(in: &bag)
        }
        // Nothing reading, paused or asking: a double or triple tap that only
        // stops, pauses or answers would do nothing, so single taps that read
        // needn't wait 0.3 s to rule them out.
        Publishers.CombineLatest3(reader.$state, announcer.$isAsking, settings.$gestures)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, asking, gestures in
                guard let self else { return }
                let reads: Set<ReadAction> = [.smartRead, .paragraph, .sentence, .fromHere, .section, .visible, .window]
                let idleOnly: Set<ReadAction> = [.stop, .pauseResume, .none]
                var fingers = Set<Int>()
                if state == .idle, !asking {
                    for f in 3...5 where gestures[TrackpadTap(fingers: f, taps: 1)].map(reads.contains) == true
                        && (2...3).allSatisfy({ gestures[TrackpadTap(fingers: f, taps: $0)].map(idleOnly.contains) ?? true }) {
                        fingers.insert(f)
                    }
                }
                self.trackpad.setInstant(fingers)
            }.store(in: &bag)
        settings.$readScope.sink { [weak self] in self?.grabber.readScope = $0 }.store(in: &bag)
        settings.$gestures.combineLatest(settings.$gesturesEnabled).sink { [weak self] gestures, enabled in
            guard let self, !Self.isSecondCopy else { return }
            if enabled {
                self.trackpad.start(maxTaps: Self.maxTaps(gestures))
            } else {
                self.trackpad.stop()
            }
        }.store(in: &bag)
        reader.objectWillChange.sink { [weak self] in DispatchQueue.main.async { self?.hud.update() } }.store(in: &bag)
        reader.onWord = { [weak self] word, next, place, locator in self?.hud.showWord(word, next: next, at: place, locator: locator) }
        reader.onFollow = { [weak self] locator, sentence in self?.hud.prepare(locator, sentence: sentence) }
        reader.onStateChange = { [weak self] state in
            guard let self else { return }
            self.showWhatsOn(state)
        }
        settings.$volume.sink { [weak self] _ in
            DispatchQueue.main.async { self?.reader.applyAudioSettings() }
        }.store(in: &bag)
        // Speed: the player follows at once; regeneration waits until the slider rests.
        settings.$speed.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.reader.applyAudioSettings() }
        }.store(in: &bag)
        settings.$speed.dropFirst().debounce(for: .milliseconds(400), scheduler: DispatchQueue.main).sink { [weak self] _ in
            self?.reader.speedSettingsChanged()
        }.store(in: &bag)
        settings.$easeTo.dropFirst().debounce(for: .milliseconds(400), scheduler: DispatchQueue.main).sink { [weak self] _ in
            self?.reader.speedSettingsChanged()
        }.store(in: &bag)
        settings.$slowSpeed.dropFirst().debounce(for: .milliseconds(400), scheduler: DispatchQueue.main).sink { [weak self] _ in
            self?.reader.speedChanged()
        }.store(in: &bag)
        settings.$boostSpeed.dropFirst().debounce(for: .milliseconds(400), scheduler: DispatchQueue.main).sink { [weak self] _ in
            self?.reader.speedChanged()
        }.store(in: &bag)

        // Off applies at once; on, from the next reading.
        settings.$easeLongReadings.dropFirst().removeDuplicates().filter { !$0 }.sink { [weak self] _ in
            DispatchQueue.main.async { self?.reader.dropEasing() }
        }.store(in: &bag)
        mediaKeys = MediaKeys(reader: reader, settings: settings)

        // Trackpads go away across sleep and when a Magic Trackpad connects.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if !Self.isSecondCopy { self?.restartTrackpad() } }
        }

        // Wake up web-content accessibility in browsers and Electron apps ahead of the first tap.
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            grabber.enableWebAccessibility(pid: app.processIdentifier)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { _ = self?.grabber.enableWebAccessibility(pid: app.processIdentifier) }
        }

        if !Self.isSecondCopy {
            notifications.start()
            pageWatcher.start()
            sessionWatcher.start()
        } else {
            reader.testMuted = true  // a test copy never plays sound or touches media
        }
        #if TEST_COMMANDS
        handleDebugArguments()
        #endif
        if !AXIsProcessTrusted() { openSettings(tab: .general) }
    }

    /// The menu bar shows a microphone for as long as a conversation listens. Esc stops
    /// what's being read, or Claude's reply.
    private func showWhatsOn(_ state: Reader.State) {
        statusItem.button?.image = NSImage(systemSymbolName: talk.isListening ? "mic.fill" : state == .idle ? "headphones" : "waveform",
                                           accessibilityDescription: "Earshot")
        // (Esc works in every app: a test copy would take the user's own.)
        hotKeys.setEscapeActive(!Self.isSecondCopy && (state != .idle || talk.isOn && talk.canHush) && settings.escapeStops)
    }

    private var mediaKeys: MediaKeys?
    private var lastReading = Date()
    private var lastSpaceChange = Date.distantPast
    private var lastGesture = Date.distantPast
    private let stallQueue = DispatchQueue(label: "earshot.stalls", qos: .utility)
    private var stallTimer: DispatchSourceTimer?

    /// Logs whenever the app is slow to respond (main thread busy > 0.3 s), so
    /// a freeze leaves a trace of what was happening around it.
    private func watchForStalls() {
        // A .common-mode timer keeps firing while a menu is open, so tracking
        // time doesn't count; a genuinely blocked main thread still delays it.
        var last = Date()
        // While the Mac sleeps it wakes briefly now and then for upkeep (no
        // screen); the gap before such a wake isn't the app being busy.
        var asleep = false
        var wokeAt = Date.distantPast
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in asleep = true }
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in asleep = true }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in asleep = false; wokeAt = Date() }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in asleep = false; wokeAt = Date() }
        let t = Timer(timeInterval: 2, repeats: true) { _ in
            let now = Date()
            let lag = now.timeIntervalSince(last) - 2
            // Over 30 s is the Mac having slept, not the app being busy.
            if lag > 0.3, lag < 30, !asleep, now.timeIntervalSince(wokeAt) > 5 {
                Log.write("stall: the app was busy for \(Int(lag * 1000)) ms")
            }
            last = now
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        // Once everything has started, and now and then for what was added since.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { KeepInMemory.hold() }
        let keep = Timer(timeInterval: 300, repeats: true) { _ in KeepInMemory.hold() }
        keep.tolerance = 30
        RunLoop.main.add(keep, forMode: .common)
    }

    private var boostPressedAt = Date.distantPast

    /// Holding the boost key is a burst: back to normal speed on release.
    private func boostReleased() {
        if reader.boosted, Date().timeIntervalSince(boostPressedAt) > 0.45 { reader.setBoost(false) }
    }

    // MARK: Phone link

    private var audioFromSink: AnyCancellable?

    private var readingSink: AnyCancellable?
    private var silenceRelease: DispatchWorkItem?

    /// Earshot's voice and highlight straight to the RustDesk Phone app (PhoneLink),
    /// and the Mac kept silent while it's heard there (MacSilencer).
    private func startPhoneLink() {
        MacSilencer.restoreLeftover()
        let link = PhoneLink.shared
        link.attach(to: audio.phoneTapNode)
        link.onSetMode = { [weak self] mode in
            Log.write("phone link: the phone chose sound on the \(mode.rawValue)")
            self?.settings.audioFrom = mode
        }
        link.onChange = { [weak self] in self?.phoneLinkChanged() }
        link.start(mode: settings.audioFrom)
        audioFromSink = settings.$audioFrom.dropFirst().sink { PhoneLink.shared.setMode($0) }
        readingSink = reader.$state.sink { PhoneLink.shared.setReading("\($0)") }
    }

    private func phoneLinkChanged() {
        let link = PhoneLink.shared
        let only = link.phoneOnly
        if only { talk.end("Talking works on the Mac, not over the phone") }
        audio.setMacMuted(only)
        silenceRelease?.cancel()
        silenceRelease = nil
        if only {
            MacSilencer.engage()
        } else if MacSilencer.engaged {
            // A phone that drops for a moment is back within seconds: wait a little before
            // the Mac's sound comes back. Choosing "Mac" on purpose applies at once.
            let wait: Double = link.connected ? 0 : 8
            let work = DispatchWorkItem { [weak self] in
                guard let self, !PhoneLink.shared.phoneOnly else { return }
                if !PhoneLink.shared.connected, self.reader.isActive {
                    Log.write("phone link: the phone left while reading; stopping")
                    self.reader.stop()
                }
                MacSilencer.release()
            }
            silenceRelease = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }
    }


    @objc private func chooseAudioFrom(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let mode = AudioFrom(rawValue: raw) else { return }
        settings.audioFrom = mode
    }

    @objc private func stopRoom() { PhoneLink.shared.stopRoom() }

    @objc private func forgetPhones() { PhoneLink.shared.forgetPhones() }

    func applicationWillTerminate(_ note: Notification) {
        FastMode.set(nil)
        DarkScreen.set(false)
        talk.quit()
        MacSilencer.release()
        PhoneMode.teardown()
        reader.stop()
        kokoro.stop()
    }

    private func restartTrackpad() {
        guard settings.gesturesEnabled else { return }
        trackpad.restart(maxTaps: Self.maxTaps(settings.gestures))
    }

    private static func maxTaps(_ gestures: [TrackpadTap: ReadAction]) -> [Int: Int] {
        gestures.filter { $0.value != .none }.keys.reduce(into: [:]) { $0[$1.fingers] = max($0[$1.fingers] ?? 1, $1.taps) }
    }

    // MARK: Actions

    func perform(_ action: ReadAction) {
        switch action {
        case .smartRead:
            if let sel = grabber.selection() { start(sel) } else { grabAndRead(.paragraph) }
        case .paragraph: grabAndRead(.paragraph)
        case .sentence: grabAndRead(.sentence)
        case .fromHere: grabAndRead(.fromHere)
        case .window: grabAndRead(.window)
        case .section: grabAndRead(.section)
        case .visible: grabAndRead(.visible)
        case .selection:
            if let sel = grabber.selection() { start(sel) } else { reader.flash("Nothing selected") }
        case .pauseResume: reader.togglePause()
        case .stop:
            if talk.isOn, !reader.isActive { talk.hush() } else if !announcer.dismissPending() { reader.stop() }
        case .dictate: break  // removed
        case .boost:
            boostPressedAt = Date()
            reader.setBoost(!reader.boosted)
        case .slowMode:
            reader.setSpeedMode(reader.speedMode == .slow ? .normal : .slow)
        case .readNotification: announcer.readLatestOrAnswer()
        case .summarize: if talk.isOn { reader.flash("End the voice conversation first") } else { summarize() }
        case .autoReadToggle: pageWatcher.togglePin()
        case .autoReadOnOff: pageWatcher.toggleEnabled()
        case .readLatestReply: readLatestReply()
        case .whatsNeeded: sayWhatsNeeded()
        case .playQueue: listeningQueue.playOrSkip()
        case .clipboard:
            if let s = NSPasteboard.general.string(forType: .string), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reader.read(s, source: "clipboard")
            } else {
                reader.flash("The clipboard has no text")
            }
        case .readAgain:
            if let last = reader.history.first { reader.read(last, source: "read again") } else { reader.flash("Nothing read yet") }
        case .nextParagraph: reader.skipParagraph(1)
        case .previousParagraph: reader.skipParagraph(-1)
        case .nextSentence: reader.skip(1)
        case .previousSentence: reader.skip(-1)
        case .faster: reader.changeSpeed(by: 0.1)
        case .slower: reader.changeSpeed(by: -0.1)
        case .talk: talk.toggle()
        case .none: break
        }
    }

    /// What a tap reads: from the sentence under the pointer (or its paragraph's
    /// start), with N paragraphs above and below, as set in Settings.
    private func reachOut(_ grab: inout Grab, _ unit: GrabUnit) {
        guard unit == .paragraph else { return }
        if settings.tapStartsAtSentence, settings.paragraphsBefore == 0 { grab.text = grab.fromTap }
        if settings.paragraphsBefore > 0 || settings.paragraphsAfter != 0 {
            grab.text = TextUnits.expand(current: grab.text, before: grab.before ?? "", after: grab.after ?? "",
                                         paragraphsBefore: settings.paragraphsBefore,
                                         paragraphsAfter: settings.paragraphsAfter)
        }
    }

    /// Text being found since the first tap of a possible single tap.
    private var earlyGrab: (unit: GrabUnit, point: CGPoint, at: Date, task: Task<Grab?, Never>)?

    private func dropEarlyGrab() {
        earlyGrab?.task.cancel()
        earlyGrab = nil
    }

    /// Set while a trackpad tap is acted on.
    private var tappedAt: CGPoint?

    private func grabAndRead(_ unit: GrabUnit) {
        guard AXIsProcessTrusted() else {
            reader.flash("Earshot needs Accessibility permission")
            openSettings(tab: .general)
            return
        }
        let point = tappedAt ?? TextGrabber.pointer
        let grabber = self.grabber
        var started = Date()
        // The first tap already started finding this text: use that.
        var early: Task<Grab?, Never>?
        if let e = earlyGrab, e.unit == unit, Date().timeIntervalSince(e.at) < 1.5,
           hypot(e.point.x - point.x, e.point.y - point.y) < 12 {
            early = e.task
            started = e.at
        }
        if early == nil { dropEarlyGrab() }
        earlyGrab = nil
        // Open the earbuds' stream while the text is found (the grab runs off
        // the main thread, so this overlaps it).
        DispatchQueue.main.async { self.reader.prepareOutput() }
        Task.detached { [early] in
            let grab = if let early { await early.value } else { await grabber.grab(unit, at: point) }
            await MainActor.run {
                let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
                Log.write("grab \(unit.rawValue) in \(app): \(grab?.source ?? "nothing") in \(Int(Date().timeIntervalSince(started) * 1000)) ms\(early != nil ? " (from the first tap)" : ""): \(Log.quote(grab?.text ?? "", 80))")
                if (grab?.text.count ?? 0) < 25 {
                    // Grabbed almost nothing: record what's under the pointer, to see why.
                    let grabber = self.grabber
                    DispatchQueue.global().async { Log.write("grab: little text — under the pointer:\n  \(grabber.chainAt(point))") }
                }
                guard var grab else { self.reader.flash("Couldn't find text under the pointer"); return }
                let whole = grab.text
                self.reachOut(&grab, unit)
                if let at = grab.tapAt, !grab.text.hasPrefix(whole.prefix(40)) {
                    Log.write("tap: \(at) chars into the paragraph; starting at \(Log.quote(grab.text, 60))")
                    grab.locator?.expectJump()  // the highlight starts there too
                }
                // Pointing at a spot means "from here"; only whole windows carry on.
                self.start(grab, carryOn: unit == .window || unit == .visible)
            }
        }
    }

    /// Summary of the selection or the page under the pointer, then "Read the whole page?".
    private func summarize() {
        guard AXIsProcessTrusted() else { reader.flash("Earshot needs Accessibility permission"); return }
        // In Claude: summarize the reply under the pointer with Haiku.
        if settings.summarizeReplies, let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == Self.claudeBundleID {
            let point = TextGrabber.pointer
            let grabber = self.grabber
            let pid = app.processIdentifier
            Task {
                let grab = await Task.detached { await grabber.grab(.paragraph, at: point) }.value
                if let grab, let reply = await ReplySummarizer.findReply(containing: grab.text) {
                    summarizeReply(reply, pid: pid)
                } else if let latest = sessionWatcher.latest {
                    summarizeReply(ReplySummary.Reply(id: latest.id, text: latest.text), pid: pid)
                } else {
                    reader.flash("No Claude reply found to summarize")
                }
            }
            return
        }
        guard Summarizer.available else {
            reader.flash("Summaries need Apple Intelligence — reading the page instead")
            grabAndRead(.fromHere)
            return
        }
        let point = TextGrabber.pointer
        let grabber = self.grabber
        let selection = grabber.selection()
        reader.stop()
        reader.hold("Summarizing…")
        Task {
            let grab: Grab?
            if let selection { grab = selection } else { grab = await Task.detached { await grabber.grab(.window, at: point) }.value }
            guard let grab else { reader.clearNotice(); reader.flash("Couldn't find text to summarize"); return }
            let cleaned = TextPrep.clean(grab.text, options: settings.textOptions)
            let text = selection == nil ? TextPrep.mainContent(cleaned) : cleaned
            Log.write("summarize: \(text.count) chars from \(grab.source)")
            guard text.count > 500 else {
                reader.clearNotice()
                reader.read(text, source: "short page")
                return
            }
            let started = Date()
            let summary = await Summarizer.summarizePage(text) { [weak self] done, total in
                Task { @MainActor in self?.reader.hold(total > 1 ? "Summarizing… part \(min(done + 1, total)) of \(total)" : "Summarizing…") }
            }
            reader.clearNotice()
            Log.write("summarize: \(summary?.count ?? 0) chars in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            guard let summary else {
                reader.flash("Couldn't summarize this — reading it instead")
                reader.read(text, source: "page")
                return
            }
            reader.read("Here's the gist. " + summary, source: "summary", onFinish: { [weak self] in
                guard let self else { return }
                self.announcer.askYesNo(selection == nil ? "Read the whole page?" : "Read all of it?") { yes in
                    if yes { self.reader.read(text, source: "page after summary") } else { self.reader.resumeMedia() }
                }
            })
        }
    }

    private func start(_ grab: Grab, carryOn: Bool = false) {
        if settings.flashParagraph, let f = grab.frame { hud.flash(rect: f) }
        pageWatcher.userRead(grab.text)
        listeningQueue.noteUserRead(grab.text)
        reader.read(grab.text, source: grab.source, carryOn: carryOn, locator: grab.locator)
        offerReplySummary(for: grab.text)
    }

    // MARK: Claude reply summaries

    private static let claudeBundleID = "com.anthropic.claudefordesktop"

    /// Tapped text in Claude: if it's part of a long reply, show the Summarize pill.
    private func offerReplySummary(for snippet: String) {
        guard settings.summarizeReplies, let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == Self.claudeBundleID else { return }
        let pid = app.processIdentifier
        Task {
            if let reply = await ReplySummarizer.findReply(containing: snippet) {
                offer(reply, pid: pid, from: "transcript")
                return
            }
            // A regular Claude chat (not Claude Code) keeps no file on this Mac:
            // take the chat's latest reply from the window, if that's what was tapped.
            pageWatcher.latestReply(pid: pid) { [weak self] chat in
                guard let self else { return }
                guard let final = chat?.final, ReplySummary.reply(containing: snippet, in: [ReplySummary.Reply(id: "", text: final)]) != nil else {
                    Log.write("reply summary: the tapped text isn't in a session file or the chat's latest reply")
                    return
                }
                self.offer(ReplySummary.Reply(id: "window-\(final.hashValue)", text: final), pid: pid, from: "window")
            }
        }
    }

    private func offer(_ reply: ReplySummary.Reply, pid: pid_t, from source: String) {
        guard reply.text.count >= ReplySummary.minChars, reader.isActive else { return }
        Log.write("reply summary: offered for a \(reply.text.count)-char reply (from the \(source))")
        summaryPill.show(pid: pid, phase: .offer,
                         summarize: { [weak self] in self?.summarizeReply(reply, pid: pid) },
                         readAll: { [weak self] in self?.readWholeReply(reply) })
    }

    private func summarizeReply(_ reply: ReplySummary.Reply, pid: pid_t) {
        reader.stop()
        summaryPill.show(pid: pid, phase: .working,
                         summarize: {}, readAll: { [weak self] in self?.readWholeReply(reply) })
        Task {
            let result = await replySummarizer.summarize(reply)
            // "Read all" or the close button while it was being written: drop it.
            guard summaryPill.isShown else { return }
            guard let result else {
                reader.flash("The summary didn't check out — reading the whole reply")
                readWholeReply(reply)
                return
            }
            summaryPill.set(.summary)
            reader.read("In short. " + result.text, source: "reply summary", onFinish: { [weak self] in
                // Leave "Read all" up for a few seconds after the summary.
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    if self?.reader.isActive == false { self?.summaryPill.hide() }
                }
            }, onInterrupt: { [weak self] in self?.summaryPill.hide() })
        }
    }

    private func readWholeReply(_ reply: ReplySummary.Reply) {
        summaryPill.hide()
        let text = TextPrep.clean(SessionTranscript.speakable(reply.text), options: settings.textOptions)
        listeningQueue.noteUserRead(text)
        reader.read(text, source: "whole reply")
    }


    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // The live card: status, progress, playback controls, quick speed.
        let header = NSMenuItem()
        let card = NSHostingView(rootView: MenuHeader(reader: reader, kokoro: kokoro, settings: settings,
                                                      output: audio.target(settings: settings)?.name))
        card.setFrameSize(card.fittingSize)
        header.view = card
        menu.addItem(header)
        if let today = insights.todayLine {
            let line = NSMenuItem(title: today, action: #selector(openInsights), keyEquivalent: "")
            line.target = self
            menu.addItem(line)
        }
        menu.addItem(.separator())
        add(menu, talk.isOn ? "End the voice conversation" : talk.isPaused ? "Turn the microphone back on" : "Talk with Claude", .talk)
        let talks = NSMenuItem(title: "Past voice conversations…", action: #selector(openTalks), keyEquivalent: "")
        talks.target = self
        menu.addItem(talks)
        add(menu, "Read under the pointer", .smartRead)
        add(menu, "Read the clipboard", .clipboard)
        add(menu, "Summarize this page", .summarize)
        add(menu, "Read the latest reply", .readLatestReply)
        add(menu, "What's needed from me?", .whatsNeeded)
        let waiting = listeningQueue.waiting
        if !waiting.isEmpty {
            add(menu, "Play listening queue (\(waiting.count))", .playQueue)
            let list = NSMenuItem(title: "Waiting replies", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for item in waiting {
                let entry = NSMenuItem(title: String(SessionTranscript.shortName(item.title, words: 8).prefix(60)), action: #selector(playQueued(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.id
                sub.addItem(entry)
            }
            sub.addItem(.separator())
            let clear = NSMenuItem(title: "Clear the queue", action: #selector(clearQueue), keyEquivalent: "")
            clear.target = self
            sub.addItem(clear)
            list.submenu = sub
            menu.addItem(list)
        }
        add(menu, pageWatcher.pinnedTitle.map { "Stop auto-reading “\($0.prefix(40))”" } ?? "Auto-read new text on this page", .autoReadToggle)
        // Quick control over auto-read: off, on, or held for a while.
        let auto = NSMenuItem(title: "Auto-read replies", action: #selector(menuAction(_:)), keyEquivalent: "")
        auto.target = self
        auto.representedObject = ReadAction.autoReadOnOff.rawValue
        auto.state = settings.autoReadEnabled ? .on : .off
        menu.addItem(auto)
        if settings.autoReadEnabled {
            let pause = NSMenuItem(title: pageWatcher.isPaused ? "Resume auto-read now" : "Pause auto-read for 1 hour",
                                   action: #selector(pauseAutoRead), keyEquivalent: "")
            pause.target = self
            menu.addItem(pause)
        }
        // Where the voice is heard while the RustDesk Phone app is connected.
        let phone = NSMenuItem(title: PhoneLink.shared.connected ? "Phone connected: hear Earshot on" : "When the phone connects, hear Earshot on",
                               action: nil, keyEquivalent: "")
        let phoneMenu = NSMenu()
        for (mode, title) in [(AudioFrom.phone, "The phone only (Mac silent)"), (.mac, "The Mac")] {
            let i = NSMenuItem(title: title, action: #selector(chooseAudioFrom(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = mode.rawValue
            i.state = settings.audioFrom == mode ? .on : .off
            phoneMenu.addItem(i)
        }
        if PhoneKeys.any {
            phoneMenu.addItem(.separator())
            let stop = NSMenuItem(title: "Stop the phone controlling this Mac", action: #selector(forgetPhones), keyEquivalent: "")
            stop.target = self
            phoneMenu.addItem(stop)
        }
        if PhoneLink.shared.roomOn {
            let off = NSMenuItem(title: "Turn off the camera and microphone for the phone", action: #selector(stopRoom), keyEquivalent: "")
            off.target = self
            phoneMenu.addItem(off)
        }
        phone.submenu = phoneMenu
        menu.addItem(phone)
        let more = NSMenuItem(title: "More ways to read", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu()
        for action: ReadAction in [.section, .fromHere, .visible, .window] {
            add(moreMenu, action.title, action)
        }
        more.submenu = moreMenu
        menu.addItem(more)
        if !reader.history.isEmpty {
            let recent = NSMenuItem(title: "Recently read", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (i, text) in reader.history.prefix(10).enumerated() {
                let title = text.replacingOccurrences(of: "\n", with: " ").prefix(60)
                let item = NSMenuItem(title: String(title) + (text.count > 60 ? "…" : ""), action: #selector(readHistory(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                sub.addItem(item)
            }
            recent.submenu = sub
            menu.addItem(recent)
        }
        if !announcer.history.isEmpty {
            let recent = NSMenuItem(title: "Recent notifications", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for note in announcer.history.prefix(10) {
                let item = NSMenuItem(title: "\(note.app): \(note.who)", action: #selector(readNote(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = note.id
                sub.addItem(item)
            }
            recent.submenu = sub
            menu.addItem(recent)
        }
        menu.addItem(.separator())
        let ins = NSMenuItem(title: "Insights…", action: #selector(openInsights), keyEquivalent: "")
        ins.target = self
        menu.addItem(ins)
        let s = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenu), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        menu.addItem(withTitle: "Quit Earshot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: ReadAction) {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = action.rawValue
        menu.addItem(item)
    }

    @objc private func playQueued(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let entry = listeningQueue.items.first(where: { $0.id == id }) else { return }
        listeningQueue.play(entry)
    }

    @objc private func clearQueue() { listeningQueue.clear() }

    /// A Claude session finished a turn: queue its reply and give the cue.
    /// Nothing more is read unless you ask.
    private func sessionFinished(_ f: SessionWatcher.Finished) {
        Log.write("sessions: \(Log.quote(f.title, 50)) finished (\(f.text.count) chars)")
        guard !Self.isSecondCopy else { return }  // test copies stay silent and out of sight
        if settings.queueReplies { listeningQueue.add(f) }
        guard settings.sessionDoneCue != "off" else { return }
        // In a call or meeting: no card, no sound. One quiet card when it ends.
        if settings.pauseForCalls, CallWatch.shared.inCall {
            heldInCall.insert(SessionTranscript.shortName(f.title))
            Log.write("sessions: in a call, holding the card for \(Log.quote(f.title)) until it ends")
            return
        }
        // A session that ends turn after turn (a loop) cues once in a while.
        if let last = lastCue[f.session], Date().timeIntervalSince(last) < 30 { return }
        // A session that ends turn after turn (waiting on you, or looping)
        // shows its card once in 10 minutes; the queue still keeps its latest reply.
        // Each card it shows without you listening doubles the wait, up to an hour
        // (a session checking in every 10 minutes stops tapping your shoulder).
        let gap = cardGap[f.session] ?? 600
        if let shown = lastCard[f.session], Date().timeIntervalSince(shown) < gap {
            lastCue[f.session] = Date()
            Log.write("sessions: card for \(Log.quote(f.title)) skipped (shown \(Int(Date().timeIntervalSince(shown) / 60)) min ago)")
            return
        }
        // Shown already a little while ago: a session checking in on its own.
        // (Loops send themselves new prompts, so a quiet two hours is what resets it.)
        let repeating = lastCard[f.session].map { Date().timeIntervalSince($0) < 7200 } ?? false
        lastCard[f.session] = Date()
        cardGap[f.session] = repeating ? min(gap * 2, 3600) : 600
        // Its name is said only the first time in a run; repeats get the card alone.
        let spokeRecently = repeating || (lastCue[f.session].map { Date().timeIntervalSince($0) < 300 } ?? false)
        lastCue[f.session] = Date()
        let name = SessionTranscript.shortName(f.title)
        let key = settings.queueReplies ? settings.shortcuts[.playQueue].map { "\(HotKeys.describe($0)) to listen" } : nil
        let waiting = settings.queueReplies ? listeningQueue.waiting.count : 0
        Log.write("notice: \(Log.quote(name)) is ready")
        readyCard.show(title: "\(name) is ready",
                       detail: [key, waiting > 1 ? "\(waiting) waiting" : nil].compactMap { $0 }.joined(separator: " · ").ifEmpty("Reply finished"))
        let claudeInFront = NSWorkspace.shared.frontmostApplication?.localizedName == "Claude"
        // The name is said at most once in five minutes per session.
        guard settings.sessionDoneCue == "speak", !spokeRecently, !reader.isActive, !claudeInFront, reader.canPlayNow else { return }
        Task {
            guard !(await MediaControl.otherMediaAudible()), !reader.isActive else { return }
            reader.read("\(name), done.", source: "cue", quiet: true)
        }
    }

    /// After a call: one silent card for what finished during it.
    private func callEnded() {
        guard !heldInCall.isEmpty else { return }
        let names = heldInCall.sorted()
        heldInCall = []
        let key = settings.queueReplies ? settings.shortcuts[.playQueue].map { "\(HotKeys.describe($0)) to listen" } : nil
        let title = names.count == 1 ? "\(names[0]) is ready" : "\(names.count) replies ready"
        Log.write("notice: after the call, \(names.count) ready")
        readyCard.show(title: title, detail: key ?? "Finished during your call")
    }

    func previewReadyCard() { readyCard.preview() }
    private var debugSpeakerTest = false

    /// A finished reply, from the chat in front or the newest Claude session.
    private struct LatestReply {
        var text: String
        /// The session it's from, when it isn't the one in front of you.
        var session: String?
        var locator: WordLocator?
    }

    private func findLatestReply(_ then: @escaping (LatestReply?) -> Void) {
        let newest = { self.sessionWatcher.latest.map { LatestReply(text: $0.text, session: SessionTranscript.shortName($0.title, words: 6)) } }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              AXIsProcessTrusted() else { then(newest()); return }
        pageWatcher.latestReply(pid: app.processIdentifier) { chat in
            guard let chat, !chat.final.isEmpty else { then(newest()); return }
            then(LatestReply(text: chat.final, locator: chat.locator))
        }
    }

    /// The final reply of the chat in front, with the highlight; with no chat
    /// in front, the most recent finished Claude reply.
    private func readLatestReply() {
        findLatestReply { [weak self] reply in
            guard let self else { return }
            guard let reply else { self.reader.flash("No reply found here"); return }
            let text = reply.session == nil ? TextPrep.clean(reply.text, options: self.settings.textOptions) : SessionTranscript.speakable(reply.text)
            if reply.session == nil { self.pageWatcher.userRead(text) }
            self.listeningQueue.noteUserRead(text)
            self.reader.read((reply.session.map { "\($0).\n" } ?? "") + text, source: "latest reply", locator: reply.locator)
        }
    }

    /// Says only what the latest reply wants from you: its question, or the
    /// step it leaves to you.
    private func sayWhatsNeeded() {
        reader.prepareOutput()
        findLatestReply { [weak self] reply in
            guard let self else { return }
            guard let reply else { self.reader.flash("No reply found here"); return }
            Task {
                let (ask, source) = await self.ask(in: reply)
                Log.write("what's needed: \(ask.map { "\($0.question.count) chars from the \(source)" } ?? "nothing") (\(reply.session.map { Log.quote($0) } ?? "chat in front"))")
                let name = reply.session.map { "\($0).\n" } ?? ""
                self.reader.read(name + (ask?.spoken ?? "Nothing needed from you."), source: "what's needed",
                                 locator: source == .text ? reply.locator : nil)
            }
        }
    }

    private enum AskSource { case card, text }

    /// The window shows a reply without its question card or "next step" box;
    /// the session's file has those, and the headings as written.
    private func ask(in reply: LatestReply) async -> (ReplyAsk?, AskSource) {
        let paragraph = reply.text.components(separatedBy: "\n").first { $0.count >= 40 } ?? reply.text
        let saved = await ReplySummarizer.findReply(containing: paragraph)
        if let ask = saved?.ask { return (ask, .card) }
        return (ReplyAsk.find(in: saved?.text ?? reply.text), .text)
    }

    @objc private func pauseAutoRead() {
        if pageWatcher.isPaused { pageWatcher.resume() } else { pageWatcher.pause(minutes: 60) }
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let action = ReadAction(rawValue: raw) else { return }
        // Let the menu close so the pointer target is the page, not the menu.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.perform(action) }
    }

    @objc private func readHistory(_ item: NSMenuItem) {
        guard reader.history.indices.contains(item.tag) else { return }
        reader.read(reader.history[item.tag], source: "read again")
    }

    @objc private func readNote(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String,
              let note = announcer.history.first(where: { $0.id == id }) else { return }
        reader.read("\(note.app). \(note.who). \(note.body)", source: "notification history")
    }

    @objc private func setSpeed(_ item: NSMenuItem) {
        if let s = item.representedObject as? Double { settings.speed = s }
    }

    @objc private func openSettingsMenu() { openSettings(tab: .howTo) }
    @objc private func openInsights() { openSettings(tab: .insights) }
    @objc func openSettingsFromMenu(_ sender: Any?) { openSettings(tab: .howTo) }

    private var talksWindow: NSWindow?
    @objc private func openTalks() {
        talk.history.refresh()
        if talksWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Voice conversations"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: TalkHistoryView(history: talk.history))
            w.contentMinSize = NSSize(width: 560, height: 320)
            w.setContentSize(NSSize(width: 720, height: 520))
            w.center()
            talksWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        talksWindow?.makeKeyAndOrderFront(nil)
    }

    private var settingsRoot: some View {
        SettingsView()
            .environmentObject(settings).environmentObject(kokoro).environmentObject(audio).environmentObject(reader)
            .environmentObject(announcer).environmentObject(pageWatcher)
            .environmentObject(insights).environmentObject(listeningQueue)
    }

    func openSettings(tab: SettingsTab) {
        SettingsNavigation.shared.tab = tab
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Earshot Settings"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: settingsRoot)
            w.setContentSize(NSSize(width: 920, height: 680))
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Debug (test builds only: `scripts/bundle.sh test`)

    #if TEST_COMMANDS
    /// Saves a PNG of every settings page (for checking the layout).
    private func renderSettings(to dir: String) {
        openSettings(tab: .howTo)
        let tabs = SettingsTab.allCases
        func shoot(_ i: Int) {
            guard i < tabs.count else { Log.write("render-settings: done"); return }
            SettingsNavigation.shared.tab = tabs[i]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard let window = self.settingsWindow else { return }
                let url = URL(fileURLWithPath: "\(dir)/\(i)-\(tabs[i].rawValue).png")
                Task {
                    // The real on-screen pixels (needs Screen Recording), else an offscreen render.
                    if let content = try? await SCShareableContent.current,
                       let scw = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
                        let config = SCStreamConfiguration()
                        config.width = Int(scw.frame.width * 2)
                        config.height = Int(scw.frame.height * 2)
                        if let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scw), configuration: config) {
                            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
                            shoot(i + 1)
                            return
                        }
                    }
                    if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: url)
                    }
                    shoot(i + 1)
                }
            }
        }
        shoot(0)
    }

    /// Debug: draws a view off screen and saves it as a PNG.
    private func saveShot(of view: some View, size: NSSize? = nil, to path: String) {
        let host = NSHostingView(rootView: view)
        let size = size ?? host.fittingSize
        host.setFrameSize(size)
        let w = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20000, y: -20000), size: size),
                         styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = host
        w.orderBack(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            defer { w.close() }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            Log.write("shot: \(size) saved to \(path)")
        }
    }

    /// --settings=<tab>, --say=<text>, --probe=<unit> (grab at the pointer after 3 s, log it, don't speak).
    private func handleDebugArguments() {
        for arg in CommandLine.arguments.dropFirst() {
            let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
            let value = parts.count > 1 ? parts[1] : ""
            switch parts[0] {
            case "--dump-nc":
                // Dumps Notification Center's accessibility tree a few times (banner research).
                for delay in [1.5, 3.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        guard let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else {
                            Log.write("dump-nc: not running"); return
                        }
                        Log.write("dump-nc t=\(delay):\n" + AXDump.tree(AXUIElementCreateApplication(nc.processIdentifier)))
                    }
                }
            case "--summarize-app":
                // Summarizes the named app's front page into the log, silently.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let raw = self.grabber.pageText(inApp: value) else { Log.write("summarize-app: no page text"); return }
                    let text = TextPrep.mainContent(TextPrep.clean(raw, options: self.settings.textOptions))
                    Log.write("summarize-app: \(raw.count) chars raw, \(text.count) after cleanup; starts \"\(text.prefix(60))\"")
                    let t0 = Date()
                    Task {
                        let s = await Summarizer.summarizePage(text) { d, n in Log.write("summarize-app: part \(d)/\(n)") }
                        Log.write("summarize-app: \(Int(Date().timeIntervalSince(t0) * 1000)) ms →\n\(s ?? "nil")")
                    }
                }
            case "--dump-text":
                // Writes the named app's page text to the log folder, to tune what gets read.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    let text = self.grabber.dumpTexts(inApp: value)
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/page-text.txt")
                    try? text.write(to: url, atomically: true, encoding: .utf8)
                    Log.write("dump-text: \(text.count) chars")
                }
            case "--message-probe":
                let grabber = self.grabber
                Task.detached { Log.write("message-probe:\n" + grabber.messageProbe(inApp: value)) }
            case "--autoread-test":
                // "App|open:Title|wait:5|open:Other|wait:5": a silent copy of the
                // auto-read watcher on that app (logs what it would read) while the
                // steps open sidebar sessions by name. Nothing is spoken or saved.
                let bits = value.components(separatedBy: "|")
                let live = bits.contains("live:1")
                let watcher = PageWatcher(settings: settings, reader: reader, grabber: grabber, testApp: bits[0], testLive: live)
                testWatcher = watcher
                if live { autoReadNudge = AutoReadNudge(watcher: watcher) { [weak self] in self?.statusItem.button?.window?.frame } }
                watcher.start()
                let grabber = self.grabber
                Task {
                    // The session that was open is put back at the end.
                    let appName = bits[0]
                    var home = await Task.detached { grabber.currentSidebarElement(inApp: appName) }.value
                    for step in bits.dropFirst() {
                        let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        if parts[0] == "stay" {
                            home = nil  // leave the last opened session on screen
                        } else if parts[0] == "wait" {
                            try? await Task.sleep(nanoseconds: UInt64((Double(parts[1]) ?? 1) * 1_000_000_000))
                        } else if parts[0] == "open" {
                            let app = bits[0], needle = parts[1]
                            let opened = await Task.detached { grabber.pressSidebarItem(inApp: app, containing: needle) }.value
                            Log.write("auto-read-test: --- open “\(needle)” → \(opened.map { "“\($0.prefix(50))”" } ?? "NOT FOUND")")
                        }
                    }
                    if let home {
                        let back = await Task.detached { grabber.press(home.element) }.value
                        Log.write("auto-read-test: --- back to “\(home.title.prefix(50))” \(back ? "ok" : "FAILED")")
                    }
                    Log.write("auto-read-test: finished")
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    exit(0)
                }
            case "--sidebar-probe":
                let grabber = self.grabber
                Task.detached {
                    let items = grabber.sidebarItems(inApp: value)
                    Log.write("sidebar-probe: \(items.count) rows\n" + items.map { "  \($0.role) “\($0.title.prefix(90))”" }.joined(separator: "\n"))
                }
            case "--latest-test":
                // What the "read the latest reply" key would read in that app, logged only.
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == value && $0.activationPolicy == .regular }) else { break }
                let t0 = Date()
                pageWatcher.latestReply(pid: app.processIdentifier) { chat in
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    guard let chat, !chat.final.isEmpty else { Log.write("latest-test: no chat reply found (\(ms) ms)"); return }
                    Log.write("latest-test: \(chat.final.count) chars in \(ms) ms, highlight \(chat.locator != nil ? "yes" : "no"): “\(chat.final.prefix(70).replacingOccurrences(of: "\n", with: " "))”")
                }
            case "--sessions-test":
                // Watches a folder of pretend transcripts and logs what the
                // done cue and the queue would do. Nothing is saved.
                let watcher = SessionWatcher(root: URL(fileURLWithPath: value))
                watcher.onFinished = { [weak self] in self?.sessionFinished($0) }
                watcher.onResumed = { [weak self] in
                    Log.write("sessions: \($0) got a new prompt")
                    self?.listeningQueue.remove(session: $0)
                }
                sessionWatcher = watcher
                watcher.start()
            case "--find-reply-test":
                // Which reply the tapped text belongs to, and how long finding it took.
                Task {
                    let t0 = Date()
                    let reply = await ReplySummarizer.findReply(containing: value)
                    Log.write("find-reply-test: \(reply.map { "\($0.text.count) chars, starts “\($0.text.prefix(50))”" } ?? "not found") in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                    exit(0)
                }
            case "--summary-test":
                // Finds the reply containing the text, summarizes it, logs the
                // summary and a picture of the pill. Nothing is spoken; then quits.
                Task {
                    guard let reply = await ReplySummarizer.findReply(containing: value) else {
                        Log.write("summary-test: no reply contains that text"); exit(1)
                    }
                    Log.write("summary-test: found a \(reply.text.count)-char reply")
                    let result = await self.replySummarizer.summarize(reply)
                    Log.write("summary-test: \(result.map { "by \($0.by): \($0.text)" } ?? "no summary")")
                    if let pid = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == Self.claudeBundleID })?.processIdentifier {
                        for phase in [SummaryPill.Phase.offer, .working, .summary] {
                            self.summaryPill.show(pid: pid, phase: phase, summarize: {}, readAll: {})
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            Log.write("summary-test: pill \(phase) " + self.summaryPill.snapshot(to: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Earshot/pill-\(phase).png")))
                        }
                        self.summaryPill.hide()
                    }
                    exit(0)
                }
            case "--call-test":
                // As if in a meeting: things that start on their own stay silent, a
                // tap asks first, and "Read anyway" goes on. Nothing plays: there's
                // no output allowed, so the reading stops at the headphones check.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    CallWatch.shared.debugSet(true)
                    self.audio.debugNothingAllowed = true
                    let auto = self.reader.read("A notification that must stay silent.", source: "notification", quiet: true)
                    Log.write("call-test: notification started=\(auto)")
                    var retry: (() -> Void)?
                    self.reader.onInCall = { r in retry = r; Log.write("call-test: tap asked first") }
                    self.reader.onNoOutput = { _ in Log.write("call-test: read anyway got past the call check") }
                    let tap = self.reader.read("A tapped paragraph.", source: "web text markers")
                    Log.write("call-test: tap started=\(tap)")
                    retry?()
                    self.reader.onInCall = { _ in Log.write("call-test: the next tap asked again") }
                    _ = self.reader.read("Another tapped paragraph.", source: "web text markers")
                }
            case "--speaker-test":
                // As if no headphones were connected: tap-reading offers "Read anyway";
                // pressing it must pick the speakers. Nothing is played (stopped before sound).
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.debugSpeakerTest = true
                    self.reader.testMuted = true
                    self.audio.debugNothingAllowed = true
                    let first = self.reader.read("This is a test sentence for the speaker card.", source: "web text markers")
                    Log.write("speaker-test: first read started=\(first), allowed now=\(self.audio.target(settings: self.settings)?.name ?? "none")")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/speaker-card.png")
                        Log.write("speaker-test: card " + self.speakerCard.snapshot(to: url))
                        self.audio.speakersAllowed = true
                        Log.write("speaker-test: with Read anyway the reading would play on \(self.audio.target(settings: self.settings)?.name ?? "none")")
                        self.audio.speakersAllowed = false
                        self.speakerCard.hide()
                        // The next tap must ask again.
                        self.reader.onNoOutput = { _ in Log.write("speaker-test: second tap asked again") }
                        let second = self.reader.read("Another test sentence.", source: "web text markers")
                        Log.write("speaker-test: second read started=\(second), allowed=\(self.audio.speakersAllowed)")
                    }
                }
            case "--ready-test":
                // Shows the ready card at the given place for a screenshot; the saved choice is untouched.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.readyCard.show(title: "Mac storage cleanup is ready", detail: "⌃⌥Q to listen · 2 waiting",
                                        at: ReadyCardPlace(rawValue: value) ?? .bottomRight)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/ready.png")
                    Log.write("ready-test: " + self.readyCard.snapshot(to: url))
                }
            case "--nudge-test":
                // Shows the auto-read card for a few seconds (for a screenshot).
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.pageWatcher.debugShowNudge() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/nudge.png")
                    Log.write("nudge-test: " + (self.autoReadNudge?.snapshot(to: url) ?? "none"))
                }
            case "--controls-probe":
                let grabber = self.grabber
                Task.detached { Log.write("controls-probe:\n" + grabber.controlsProbe(inApp: value)) }
            case "--chat-probe":
                let grabber = self.grabber
                Task.detached { Log.write("chat-probe:\n" + grabber.chatProbe(inApp: value)) }
            case "--watch-probe":
                // URL + cost of fetching the whole page text, for auto-read tuning.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    for _ in 0..<3 {
                        let t0 = Date()
                        let info = self.grabber.pageInfo(inApp: value)
                        Log.write("watch-probe: url=\(info?.url ?? "nil") chars=\(info?.text.count ?? -1) in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                        try? info?.text.write(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/watch-text.txt"), atomically: true, encoding: .utf8)
                    }
                }
            case "--para-test":
                // "App|needle": paragraph reach around the text containing needle (reads nothing aloud).
                let bits = value.split(separator: "|", maxSplits: 1).map(String.init)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard bits.count == 2, let el = self.grabber.findText(inApp: bits[0], needle: bits[1]) else { Log.write("para-test: not found"); return }
                    Log.write("para-test chain:\n\(self.grabber.describeAncestors(el))")
                    let n = self.grabber.blockNeighbours(of: el)
                    Log.write("para-test before (last 3):\n\(n?.before.components(separatedBy: "\n").suffix(3).joined(separator: "\n") ?? "nil")")
                    Log.write("para-test container children:\n\(self.grabber.describeChildren(of: el, up: 2))")
                    Log.write("para-test current: \(n?.current ?? "nil")")
                    Log.write("para-test after:\n\(n?.after ?? "nil")")
                    for (b, a) in [(1, 1), (0, -1), (2, 0)] {
                        let t = TextUnits.expand(current: "<<CURRENT>>", before: n?.before ?? "", after: n?.after ?? "", paragraphsBefore: b, paragraphsAfter: a)
                        Log.write("para-test reach \(b) up / \(a) down:\n\(t)")
                    }
                }
            case "--locate-test":
                // "App|needle": finds the paragraph, then each of its words on screen (silent).
                let bits = value.split(separator: "|", maxSplits: 1).map(String.init)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard bits.count == 2, let el = self.grabber.findText(inApp: bits[0], needle: bits[1]),
                          let loc = self.grabber.locatorForTest(el) else { Log.write("locate-test: not found"); return }
                    let words = SpokenWord.grouped(SpokenWord.estimated(for: loc.text, duration: 10))
                    DispatchQueue.global().async {
                        let t0 = Date()
                        var hits = 0
                        for w in words.prefix(25) {
                            let phrase = (loc.text as NSString).substring(with: w.range)
                            let box = loc.locator.locate(phrase, next: String((loc.text as NSString).substring(from: NSMaxRange(w.range)).prefix(60)))
                            if box != nil { hits += 1 }
                            Log.write("locate-test: \(phrase) → \(box.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "nil")")
                        }
                        Log.write("locate-test: \(hits)/\(min(25, words.count)) found in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                    }
                }
            case "--marker-test":
                // "App|needle": glides the word marker over a paragraph (silent, for screenshots).
                let bits = value.split(separator: "|", maxSplits: 1).map(String.init)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard bits.count == 2, let el = self.grabber.findText(inApp: bits[0], needle: bits[1]),
                          let loc = self.grabber.locatorForTest(el) else { Log.write("marker-test: not found"); return }
                    let words = SpokenWord.grouped(SpokenWord.estimated(for: loc.text, duration: 10)).prefix(30)
                    for (n, w) in words.enumerated() {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(n) * 0.25) {
                            self.hud.showWord((loc.text as NSString).substring(with: w.range), next: (loc.text as NSString).substring(from: NSMaxRange(w.range)).prefix(60).description, locator: loc.locator)
                        }
                    }
                    // Screenshots of the display at two moments, into the log folder.
                    for (k, t) in [(1, 1.6), (2, 3.3)] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                            Task {
                                guard let content = try? await SCShareableContent.current, let d = content.displays.first else { return }
                                let config = SCStreamConfiguration()
                                config.width = d.width * 2
                                config.height = d.height * 2
                                guard let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: config) else { Log.write("marker-test: capture failed"); return }
                                let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Earshot/marker-\(k).png")
                                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: url)
                                Log.write("marker-test: saved \(url.path)")
                            }
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(words.count) * 0.25 + 0.5) { self.hud.showWord(nil, next: "", locator: nil) }
                }
            case "--locate-own":
                // Repeated words + reading that starts above the tapped paragraph, in Earshot's own window.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let paras = ["The cat sat on the mat and the dog sat on the rug in the hall.",
                                 "Then the dog ran to the door and the cat ran to the window of the hall.",
                                 "In the end the cat and the dog both sat by the fire in the hall."]
                    let full = paras.joined(separator: "\n")
                    let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 360, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
                    let tv = NSTextView(frame: NSRect(x: 10, y: 10, width: 340, height: 180))
                    tv.string = full
                    window.contentView?.addSubview(tv)
                    window.orderFrontRegardless()
                    let root = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
                    let start = (full as NSString).range(of: paras[1]).location  // tapped paragraph 2
                    let spoken = paras[0] + " " + paras[1]                         // reach: one paragraph above
                    DispatchQueue.global().async {
                        func find(_ e: AXUIElement) -> AXUIElement? {
                            var r: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                            if (r as? String) == "AXTextArea" { return e }
                            var k: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
                            for c in k as? [AXUIElement] ?? [] { if let f = find(c) { return f } }
                            return nil
                        }
                        guard let el = find(root) else { Log.write("locate-own: no text view"); return }
                        let loc = self.grabber.textViewLocator(el, text: full, start: start)
                        let words = SpokenWord.grouped(SpokenWord.estimated(for: spoken, duration: 10))
                        var lastY = -1.0, lastX = -1.0, wrong = 0
                        for w in words {
                            let ns = spoken as NSString
                            let phrase = ns.substring(with: w.range)
                            let box = loc.locate(phrase, next: String(ns.substring(from: NSMaxRange(w.range)).prefix(60)))
                            if let b = box, (b.minY < lastY - 1 || (abs(b.minY - lastY) < 1 && b.minX < lastX)) { wrong += 1 }
                            if let b = box { lastY = b.minY; lastX = b.minX }
                            Log.write("locate-own: \(phrase) → \(box.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "nil") at \(loc.lastRange.map { "\($0.location)" } ?? "-")")
                            loc.lastRange = nil
                        }
                        Log.write("locate-own: \(words.count) words, \(wrong) out of order")
                        DispatchQueue.main.async { window.close() }
                    }
                }
            case "--follow-own":
                // A long page in Earshot's own window, read muted with the highlight:
                // logs how far the page scrolled. It must stay still unless the pointer
                // is over it. "under": it is; "away": then the window goes from
                // under the pointer and comes back, and another chat takes the
                // text's place for a while; "beside": the pointer is over a
                // second pane, next to the one being read; "leave": the window goes mid-glide.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let m = NSEvent.mouseLocation, sf = NSScreen.main?.frame ?? .zero
                    let x = m.x < sf.midX ? sf.maxX - 740 : 40
                    let rect = value == "beside" ? NSRect(x: m.x - 100, y: m.y - 120, width: 700, height: 240)
                        : ["away", "leave"].contains(value) ? NSRect(x: m.x - 350, y: m.y - 120, width: 700, height: 240)
                        : value == "under" ? NSRect(x: m.x - 350, y: m.y - 210, width: 700, height: 420)
                                                : NSRect(x: x, y: m.y < sf.midY ? sf.maxY - 520 : 80, width: 700, height: 420)
                    let w = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
                    w.title = "Earshot follow test"
                    let web = WKWebView(frame: w.contentView!.bounds)
                    web.autoresizingMask = [.width, .height]
                    w.contentView?.addSubview(web)
                    let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                        .appendingPathComponent("../../Tests/pages/long.html").standardized
                    web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
                    w.orderFrontRegardless()
                    // "rebuild": the text sits in one area, like a chat's message list.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if value.hasPrefix("rebuild") {
                            web.evaluateJavaScript("document.body.innerHTML = '<main>' + document.body.innerHTML + '</main>'; 1")
                        }
                        if value == "beside" { web.evaluateJavaScript(Self.twoPanes) { _, e in if let e { Log.write("follow-own: \(e)") } } }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        let me = ProcessInfo.processInfo.processIdentifier
                        self.grabber.enableWebAccessibility(pid: me)
                        DispatchQueue.global().async {
                            var hit: AXUIElement?
                            for _ in 0..<6 where hit == nil { hit = self.grabber.findText(inApp: "pid:\(me)", needle: "Paragraph 1."); if hit == nil { sleep(1) } }
                            guard let el = hit, let g = self.grabber.grabForTest(el), let gl = g.locator else {
                                Log.write("follow-own: no page text"); DispatchQueue.main.async { w.close() }; return
                            }
                            DispatchQueue.main.async {
                                if value.hasPrefix("rebuild") { Self.rebuildPage(web, blank: value == "rebuild-blank" ? 1.5 : 0) }
                                Log.write("follow-own: pointer over the page: \(NSMouseInRect(NSEvent.mouseLocation, w.frame, false))")
                                self.reader.testMuted = true
                                KeepInMemory.hold()
                                self.audio.testVirtualOutput = true
                                self.reader.read(g.text + "\n" + (g.after ?? ""), source: "muted test", quiet: true, locator: gl)
                                if value == "speed" {  // speed changes and a pause: the marker must stay with the voice
                                    for (t, mode) in [(5.0, Reader.SpeedMode.boost), (8, .normal), (11, .slow), (15, .normal)] {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.reader.setSpeedMode(mode, quiet: true) }
                                    }
                                    for t in [18.0, 20] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.reader.togglePause() } }
                                }
                                if value == "leave" {
                                    // The moment the first glide gets going, the window goes from under the pointer.
                                    Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { t in
                                        web.evaluateJavaScript("scrollY") { y, _ in
                                            guard let y = y as? Double, y > 10, t.isValid else { return }
                                            t.invalidate()
                                            w.setFrameOrigin(NSPoint(x: x, y: w.frame.minY))
                                            Log.write("follow-own: window gone at \(Int(y)) px")
                                        }
                                    }
                                }
                                if value == "away" {
                                    let home = w.frame.origin
                                    for (t, what) in [(3.0, "window gone"), (17, "window back"), (20, "other chat"), (23, "same chat")] {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                                            Log.write("follow-own: \(what)")
                                            switch what {
                                            case "window gone": w.setFrameOrigin(NSPoint(x: x, y: home.y))
                                            case "window back": w.setFrameOrigin(home)
                                            case "other chat": web.evaluateJavaScript(Self.otherChat) { _, _ in }
                                            default: web.evaluateJavaScript("document.body.innerHTML = window.kept; scrollTo(0, window.keptY); 1") { _, _ in }
                                            }
                                        }
                                    }
                                }
                                for t in stride(from: 2.0, through: 24.0, by: 2.0) {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                                        web.evaluateJavaScript("Math.round(window.scrollY) + ' / ' + [...document.querySelectorAll('.pane')].map(p => Math.round(p.scrollTop))") { y, _ in
                                            Log.write("follow-own: at \(Int(t)) s the page is scrolled \(y ?? "?") px")
                                        }
                                    }
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
                                    self.reader.stop()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { w.close() }
                                }
                            }
                        }
                    }
                }
            case "--late-voice":
                // With --read-muted: the voice arrives this many ms late each time.
                reader.debugVoiceDelay = (Double(value) ?? 0) / 1000
            case "--test-voice":
                // Test copies: read with this voice (settings stay untouched).
                if Self.isSecondCopy { reader.testVoice = value }
            case "--read-muted":
                // "App": muted reading of a long paragraph in that app, with the page
                // highlight, to measure what the app does while reading.
                waitForEngine {
                    DispatchQueue.global().async {
                        guard let el = self.grabber.findText(inApp: value, needle: "*"), let loc = self.grabber.locatorForTest(el) else {
                            Log.write("read-muted: nothing found"); return
                        }
                        DispatchQueue.main.async {
                            self.reader.testMuted = true
                            self.reader.read(loc.text, source: "muted test", quiet: true, locator: loc.locator)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                                self.reader.stop()
                                self.reader.testMuted = Self.isSecondCopy
                            }
                        }
                    }
                }
            case "--extract-test":
                // A page with every awkward structure, in Earshot's own window: logs what
                // "read from the first paragraph to the end" would read, line by line.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.extractTest(app: value) }
            case "--wake-test":
                // Puts the voice to sleep, then a muted reading: logs how long waking takes.
                waitForEngine {
                    self.kokoro.sleep()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        self.reader.testMuted = true
                        Log.write("wake-test: reading while asleep")
                        self.reader.read("Testing how quickly the voice wakes up after it was put to sleep.", source: "wake test", quiet: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                            self.reader.stop()
                            self.reader.testMuted = Self.isSecondCopy
                        }
                    }
                }
            case "--tap-test":
                // "App": pretends to tap words all over the text visible in that app and
                // checks that reading would start at the sentence holding each one.
                // Reads page text only: no pointer, no sound.
                let grabber = self.grabber
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == value }) else { break }
                Task.detached {
                    TextGrabber.testHitPID = app.processIdentifier
                    defer { TextGrabber.testHitPID = nil }
                    grabber.enableWebAccessibility(pid: app.processIdentifier)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    var good = 0, bad = 0, before = 0, slowest = 0.0
                    for (point, word, text) in grabber.visibleWords(pid: app.processIdentifier, every: 9).prefix(80) {
                        guard let g = await grabber.grab(.paragraph, at: point), g.source == "web text markers" else { continue }
                        if let el = grabber.elementForTest(at: point) {
                            let t = Date()
                            _ = grabber.wordOffset(in: el, at: point)
                            slowest = max(slowest, Date().timeIntervalSince(t))
                        }
                        let sentence = TextUnits.substring(.sentence, in: g.text, at: g.tapAt ?? 0)
                        let tapped = g.tapAt.map { String((g.text as NSString).substring(from: min($0, (g.text as NSString).length)).prefix(word.count)) }
                        if tapped == word, g.fromTap.hasPrefix(sentence) { good += 1 } else {
                            bad += 1
                            if bad <= 15 { Log.write("tap-test: tapped “\(word)” in “\(text.prefix(40))” but got “\(tapped ?? "nothing")”; paragraph “\(g.text.prefix(70))”, element \(grabber.elementForTest(at: point).map { grabber.describeForTest($0, at: point) } ?? "none")") }
                        }
                        if !g.text.hasPrefix(sentence) { before += 1 }
                    }
                    Log.write("tap-test: \(good) of \(good + bad) taps found their word; \(before) are past the paragraph's first sentence; slowest lookup \(Int(slowest * 1000)) ms")
                }
            case "--finder-test":
                // Follows a reading through Tests/pages/finder.html in a window behind
                // the others: straight on, after the page rebuilt its text, and after
                // skips far ahead and back. Logs the words placed; plays nothing.
                let w = NSWindow(contentRect: NSRect(x: 40, y: 80, width: 700, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                let web = WKWebView(frame: w.contentView!.bounds)
                w.contentView?.addSubview(web)
                let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Tests/pages/finder.html").standardized
                web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
                w.orderBack(nil)
                let grabber = self.grabber
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    defer { DispatchQueue.main.async { w.close() } }
                    let me = ProcessInfo.processInfo.processIdentifier
                    grabber.enableWebAccessibility(pid: me)
                    var hit: AXUIElement?
                    for _ in 0..<6 where hit == nil {
                        hit = grabber.findText(inApp: "pid:\(me)", needle: "Openingline")
                        if hit == nil { sleep(1) }
                    }
                    guard let el = hit, let g = grabber.grabForTest(el), let finder = g.locator else {
                        Log.write("finder-test: no page text"); return
                    }
                    let lines = (g.text + "\n" + (g.after ?? "")).components(separatedBy: "\n")
                    Log.write("finder-test: tables read as: \(lines[1...6].joined(separator: " / "))")
                    func follow(_ name: String, _ range: Range<Int>) {
                        let words = lines[range].joined(separator: " ").split(separator: " ").map(String.init)
                        let placed = words.indices.filter { i in
                            usleep(20_000)
                            return finder.locate(words[i], next: words[(i + 1)...].prefix(5).joined(separator: " ")) != nil
                        }.count
                        Log.write("finder-test: \(name): \(placed) of \(words.count) words placed")
                    }
                    follow("straight on", 7..<10)
                    DispatchQueue.main.sync { web.evaluateJavaScript("rebuild()") }
                    usleep(600_000)
                    follow("after a rebuild", 10..<14)
                    finder.expectJump()
                    follow("skipped far ahead", 38..<41)
                    finder.expectJump()
                    follow("skipped back", 8..<11)
                    Log.write("finder-test: done")
                }
            case "--media-keys-test":
                // Muted reading that logs its state while media keys are pressed.
                // Only run it with a script that quits it unless Earshot is the
                // "now playing" app by then: the presses would reach another app.
                waitForEngine {
                    self.reader.testMuted = true
                    self.reader.testMediaKeys = true
                    let text = (1...12).map { "Paragraph \($0) has a first sentence. It also has a second one, a little longer than the first." }.joined(separator: "\n")
                    self.reader.read(text, source: "media keys test")
                    let steps: [(String, () -> Void)] = [
                        ("play/pause", { MediaControl.press(.playPause) }), ("play/pause", { MediaControl.press(.playPause) }),
                        ("next", { MediaControl.press(.next) }), ("previous", { MediaControl.press(.previous) }), ("stop", { self.reader.stop() }),
                    ]
                    for (k, step) in steps.enumerated() {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5 + Double(k) * 1.2) {
                            Log.write("media-keys-test: before \(step.0): \(self.reader.state), sentence \(self.reader.position)")
                            step.1()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { Log.write("media-keys-test: after \(step.0): \(self.reader.state), sentence \(self.reader.position)") }
                        }
                    }
                }
            case "--ramp-test":
                // Muted long reading: logs the speed each sentence was made at,
                // then leaves the climb part-way ("--ramp-test=full": climbs to the top;
                // "--ramp-test=changes": the speed settings and keys change on the way;
                // "--ramp-test=code": with lines of code;
                // "--ramp-test=edges": quick key presses, and changes during a notification or boost).
                waitForEngine {
                    self.reader.testMuted = true
                    let text = (1...40).map { "Sentence number \($0) is about as long as an ordinary sentence in a reply, so the climb can be measured."
                        + (value == "code" && $0 % 4 == 0 ? "\ngit push origin HEAD:dev --force-with-lease --follow-tags --set-upstream --verbose\n" : " ") }.joined()
                    self.settings.speed = 2.7
                    self.settings.easeTo = 3.1
                    self.settings.easeLongReadings = true
                    self.reader.setSpeedMode(.normal, quiet: true)
                    self.reader.read(text, source: "ramp test")
                    if value == "changes" {
                        let steps: [(Double, String, () -> Void)] = [
                            (7, "normal 2.5", { self.settings.speed = 2.5 }),
                            (13, "up to 3.5", { self.settings.easeTo = 3.5 }),
                            (19, "key +0.1", { self.reader.changeSpeed(by: 0.1) }),
                            (25, "up to 2.0, under the normal speed", { self.settings.easeTo = 2.0 }),
                            (31, "up to 3.0", { self.settings.easeTo = 3.0 }),
                            (37, "normal 3.2, over the top", { self.settings.speed = 3.2 }),
                        ]
                        for (t, what, run) in steps {
                            DispatchQueue.main.asyncAfter(deadline: .now() + t) { Log.write("ramp-test: — \(what)"); run() }
                        }
                    }
                    if value == "edges" {
                        var place: Reader.Snapshot?
                        let steps: [(Double, String, () -> Void)] = [
                            (4, "up to 2.7, no climb", { self.settings.easeTo = 2.7 }),
                            (7, "4 quick slower keys, to 2.3", { for _ in 1...4 { self.reader.changeSpeed(by: -0.1) } }),
                            (11, "interrupted; normal 2.0, up to 2.5", {
                                place = self.reader.snapshot()
                                self.reader.read("A short line in between.", source: "notification test", quiet: true)
                                self.settings.speed = 2.0
                                self.settings.easeTo = 2.5
                            }),
                            (11.2, "back to the reading", { if let place { self.reader.restore(place) } }),
                            (17, "boost", { self.reader.setBoost(true) }),
                            (17.3, "normal 3.0 while boosted", { self.settings.speed = 3.0 }),
                            (18, "boost off", { self.reader.setBoost(false) }),
                        ]
                        for (t, what, run) in steps {
                            DispatchQueue.main.asyncAfter(deadline: .now() + t) { Log.write("ramp-test: — \(what)"); run() }
                        }
                    }
                    for k in 1...(value.isEmpty ? 12 : value == "full" ? 25 : 21) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) * 2) { Log.write("ramp-test: \(self.reader.debugSpeedState)") }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if value.isEmpty { self.reader.dropEasing() } }
                    DispatchQueue.main.asyncAfter(deadline: .now() + (value.isEmpty ? 25 : value == "full" ? 51 : 43)) { self.reader.stop(); Log.write("ramp-test: done") }
                }
            case "--whats-needed-test":
                // What "What's needed from me?" would say for the chat in an app's
                // window ("--whats-needed-test=Claude"), without saying it.
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == value }) else { break }
                let started = Date()
                pageWatcher.latestReply(pid: app.processIdentifier) { chat in
                    guard let chat, !chat.final.isEmpty else { Log.write("whats-needed-test: no reply"); return }
                    Task {
                        let (ask, source) = await self.ask(in: LatestReply(text: chat.final))
                        Log.write("whats-needed-test: \(chat.final.count) chars, from the \(source) in \(Int(Date().timeIntervalSince(started) * 1000)) ms: “\(ask?.spoken ?? "nothing")”")
                    }
                }
            case "--chat-look":
                // Which Claude chat a voice conversation would send to, and why not. Writes nothing.
                Task.detached {
                    let from = Date()
                    let found: String
                    do { let c = try ChatBox.open(); found = "\(c.id), \(c.mode), \(Log.quote(c.title)), last \(c.last.count) chars" } catch { found = (error as? ChatBox.Problem)?.words ?? "?" }
                    Log.write("chat-look: \(found) in \(Int(Date().timeIntervalSince(from) * 1000)) ms")
                }
            case "--talk-test":
                // A whole conversation with sound files for the microphone, muted, with the real
                // Claude: "say:a.wav|until:speaking|say:b.wav|until:listening|wait:2|end".
                audio.testVirtualOutput = true
                waitForEngine { self.talk.runTest(value) }
            case "--talk-shot":
                talk.saveShots(to: URL(fileURLWithPath: value))
                talk.history.waitUntilKept()
                talk.history.refresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.saveShot(of: TalkHistoryView(history: self.talk.history), size: NSSize(width: 720, height: 520), to: value + "/talk-history.png")
                }
                ChatConfirm.save(to: URL(fileURLWithPath: value).appendingPathComponent("talk-confirm.png"))
                Task { await ChatConfirm.tryKeys() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 9) { exit(0) }
            case "--one-line-test":
                // Muted: one short line on a closed output. The voice is often
                // ready before the earbuds are open; the line must still play.
                waitForEngine {
                    self.reader.testMuted = true
                    let began = Date()
                    self.reader.debugOpenDelay = 0.7
                    self.reader.read("Test session, done.", source: "one-line test", quiet: true, onFinish: {
                        Log.write("one-line-test: played to the end in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
                    })
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        if self.reader.isActive { Log.write("one-line-test: STUCK, never played") }
                    }
                }
            case "--follow-test":
                // "App|needle": reads nothing aloud. Prepares the reading a tap there would
                // make and runs every word through the page finder, logging where it fails.
                DispatchQueue.global().async {
                    var hit: AXUIElement?
                    for _ in 0..<4 where hit == nil {  // the page tree may take a moment to come back
                        let app = value.components(separatedBy: "|")[0], needle = value.components(separatedBy: "|")[1]
                        if needle.hasPrefix("@") {  // "App|@x,y": the text at that point, if that app shows there
                            let n = needle.dropFirst().components(separatedBy: ",").compactMap(Double.init)
                            let at = CGPoint(x: n.first ?? 0, y: n.last ?? 0)
                            let owner = DispatchQueue.main.sync { SmoothScroller.windowOwner(at: at) }
                            let there = owner.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } == app
                            if there, let owner { self.grabber.enableWebAccessibility(pid: owner); usleep(500_000); hit = self.grabber.elementForTest(at: at) }
                        } else { hit = self.grabber.findText(inApp: app, needle: needle) }
                        if hit == nil { sleep(1) }
                    }
                    guard let el = hit,
                          var g = self.grabber.grabForTest(el),
                          // "App|needle|rebuilt": as if every element known at the tap were gone.
                          let loc = value.hasSuffix("|rebuilt") ? self.grabber.rebuiltLocatorForTest(el) : g.locator
                    else { Log.write("follow-test: no grab"); return }
                    let s = DispatchQueue.main.sync { self.settings }
                    g.text = TextUnits.expand(current: g.text, before: g.before ?? "", after: g.after ?? "",
                                              paragraphsBefore: s.paragraphsBefore, paragraphsAfter: s.paragraphsAfter)
                    let text = TextPrep.apply(s.pronunciations, to: TextPrep.clean(g.text, options: s.textOptions))
                    var found = 0, missed = 0, run = 0, longest = 0, back = 0, last = 0
                    let began = Date()
                    defer { Log.write("follow-test: \(Int(Date().timeIntervalSince(began) * 1000 / Double(max(1, found + missed)))) ms per word") }
                    let pieces = TextPrep.pieces(text, technical: s.technicalText)
                    // The first word's marker: page read when it's spoken, or ahead of it.
                    if let first = pieces.firstIndex(where: { !$0.technical }) {
                        for ahead in [false, true, false, true] {
                            loc.follow(pieces.map(\.text))
                            if ahead { loc.prepare(sentence: first) }
                            let t0 = Date()
                            let box = loc.locate(at: SpokenPlace(sentence: first, range: NSRange(location: 0, length: 1)), "", next: "")
                            Log.write("follow-test: first word \(box == nil ? "NOT found" : "found") in \(Int(Date().timeIntervalSince(t0) * 1000)) ms, page read \(ahead ? "ahead" : "then")")
                        }
                    }
                    loc.follow(pieces.map(\.text))
                    // Counts only: this runs on other apps' windows, whose text stays out of the log.
                    for (i, piece) in pieces.enumerated() where !piece.technical {
                        let ns = piece.text as NSString
                        for w in SpokenWord.grouped(SpokenWord.estimated(for: piece.text, duration: 10)) {
                            let next = String(ns.substring(from: NSMaxRange(w.range)).prefix(60))
                            if loc.locate(at: SpokenPlace(sentence: i, range: w.range), ns.substring(with: w.range), next: next) != nil {
                                found += 1; run = 0
                                if let at = (loc as? TextRunLocator)?.lastRange?.location {
                                    if at < last { back += 1 }
                                    last = at
                                }
                            } else { missed += 1; run += 1; longest = max(longest, run) }
                        }
                    }
                    Log.write("follow-test: \(back) times back up the page")
                    Log.write("follow-test: visible \(loc.visibleArea().map { "\($0)" } ?? "unknown"), text below ends at \(loc.visibleArea().flatMap { loc.pageBottom(below: $0) }.map { "\(Int($0))" } ?? "none"); \(loc.debugView)")
                    Log.write("follow-test: \(found) found, \(missed) missed, at most \(longest) in a row")
                    if let v = loc.visibleArea() {  // where the pointer would let it scroll: a map of the window
                        for row in stride(from: 0.1, through: 0.95, by: 0.17) {
                            let marks = stride(from: 0.02, through: 0.99, by: 0.08).map { col -> String in
                                loc.scrollArea(under: CGPoint(x: v.minX + v.width * col, y: v.minY + v.height * row)) == nil ? "." : "#"
                            }
                            Log.write("follow-test: scrolls at \(marks.joined())")
                        }
                        Log.write("follow-test: scroll area \(loc.scrollArea(under: CGPoint(x: v.midX, y: v.midY)).map { "\($0)" } ?? "none at the middle")")
                    }
                }
            case "--scroll-test":
                // "App|needle": glides that app's page 150 px up and back with
                // Earshot's scroll steps (pointer must rest over the page),
                // logging how far the text really moved.
                DispatchQueue.global().async {
                    let parts = value.components(separatedBy: "|")
                    guard let el = self.grabber.findText(inApp: parts[0], needle: parts[1]),
                          let f0 = self.grabber.elementFrame(el) else { Log.write("scroll-test: no text"); return }
                    var pid: pid_t = 0
                    AXUIElementGetPid(el, &pid)
                    let view = CGRect(x: 0, y: 0, width: 20000, height: 20000)  // the window check still applies
                    let ok = DispatchQueue.main.sync { SmoothScroller.pointerOver(pid: pid, area: view) }
                    func glide(_ dy: CGFloat) {
                        for _ in 0..<10 { DispatchQueue.main.sync { _ = SmoothScroller.post(-dy / 10, area: view) }; usleep(16_000) }
                        usleep(300_000)
                    }
                    glide(-150)
                    let f1 = self.grabber.elementFrame(el)
                    glide(150)
                    let f2 = self.grabber.elementFrame(el)
                    let m = CGEvent(source: nil)?.location ?? .zero
                    Log.write("scroll-test: mouse \(m) view \(view) owner \(DispatchQueue.main.sync { SmoothScroller.windowOwner(at: m) } ?? -1) pid \(pid)")
                    Log.write("scroll-test: can scroll \(ok), y \(Int(f0.minY)) → \(f1.map { Int($0.minY) } ?? -1) → \(f2.map { Int($0.minY) } ?? -1)")
                }
            case "--room-test":
                // "App|needle": the chain of boxes above that text (to find the
                // scrolling content's true height).
                DispatchQueue.global().async {
                    let parts = value.components(separatedBy: "|")
                    guard let el = self.grabber.findText(inApp: parts[0], needle: parts[1]) else { Log.write("room-test: no text"); return }
                    Log.write("room-test: visible \(self.grabber.visibleFrame(of: el).map { "\($0)" } ?? "?")")
                    for line in self.grabber.lastTexts(near: el, count: 25) { Log.write("room-test: \(line)") }
                    if let v = self.grabber.visibleFrame(of: el) ?? nil {
                        let t = Date()
                        let web = self.grabber.webAreaFrame(of: el) ?? v
                        Log.write("room-test: page bottom below \(web): \(self.grabber.pageBottom(from: el, below: web, column: self.grabber.elementFrame(el).map { $0.minX...$0.maxX }).map { "\($0)" } ?? "none") in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
                    }
                }
            case "--voices-shot":
                // Renders the Phonon group of the voice picker to a PNG (layout check).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let group = VoiceCatalog.grouped(available: []).last!
                    let view = Form {
                        Section {
                            ForEach(group.voices, id: \.self) { id in
                                HStack {
                                    Image(systemName: "circle").foregroundStyle(.secondary)
                                    Text(VoiceCatalog.label(id))
                                    Spacer()
                                    Image(systemName: "play.circle").foregroundStyle(.secondary)
                                }
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.title)
                                Text(group.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.formStyle(.grouped).frame(width: 560, height: 560)
                    let card = NSHostingView(rootView: view)
                    card.setFrameSize(NSSize(width: 560, height: 560))
                    let w = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20000, y: -20000), size: card.frame.size),
                                     styleMask: .borderless, backing: .buffered, defer: false)
                    w.appearance = NSAppearance(named: .darkAqua)
                    w.contentView = card
                    w.orderBack(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds)!
                        card.cacheDisplay(in: card.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: value))
                        w.orderOut(nil)
                    }
                }
            case "--menu-shot":
                // Renders the menu-bar popup card to a PNG (layout check).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.saveShot(of: MenuHeader(reader: self.reader, kokoro: self.kokoro, settings: self.settings, output: "OnePlus Buds 4")
                        .background(Color(red: 0.15, green: 0.15, blue: 0.16)), to: value)
                }
            case "--settings-shot":
                // "voice|/path.png": renders a Settings page to a PNG, off screen.
                let bits = value.split(separator: "|").map(String.init)
                guard bits.count == 2, let tab = SettingsTab(rawValue: bits[0]) else { break }
                SettingsNavigation.shared.tab = tab
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    self.saveShot(of: self.settingsRoot, size: NSSize(width: 860, height: 1600), to: bits[1])
                }
            case "--demo-record":
                // Records the README demo into <value>/demo.mov: a styled sample
                // document in Earshot's own window, read muted with the live word
                // highlight, the window region captured with ScreenCaptureKit.
                // The audio is synthesized separately and muxed in afterwards.
                waitForEngine { self.demoRecord(into: URL(fileURLWithPath: value, isDirectory: true)) }
            case "--marker-looks":
                // Shows and photographs the marker in each style/colour (nothing saved).
                let dir = URL(fileURLWithPath: value)
                let looks: [(HighlightStyle, HighlightColor)] = [(.soft, .blue), (.soft, .yellow), (.soft, .accent), (.bold, .yellow), (.bold, .green), (.bold, .pink)]
                for (i, look) in looks.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 1.2) {
                        self.hud.testMarkerLook(style: look.0, color: look.1, rect: CGRect(x: 820, y: 560, width: 90, height: 18),
                                                file: dir.appendingPathComponent("\(i)-\(look.0)-\(look.1).png"))
                    }
                }
            case "--marker-variant":
                // Shows the word marker mid-screen for 4 s with a given window behaviour.
                let variants: [String: NSWindow.CollectionBehavior] = [
                    "now": [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .canJoinAllApplications, .auxiliary],
                    "noaux": [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .canJoinAllApplications],
                    "old": [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle],
                    "allapps": [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications],
                ]
                HUD.overlayBehavior = variants[value] ?? HUD.overlayBehavior
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.hud.testMarker(CGRect(x: 800, y: 560, width: 120, height: 18))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.hud.testMarkerHide() }
                }
            case "--speed-test":
                // Muted reading with speed changes; logs whether audio is re-made at each speed.
                // "--speed-test=90" first stays idle 90 s (to test a cold, swapped-out engine).
                waitForEngine { DispatchQueue.main.asyncAfter(deadline: .now() + (Double(value) ?? 0)) {
                    self.reader.testMuted = true
                    let text = String(repeating: "This sentence is here so the reader has plenty of speech to work with during the test. ", count: 12)
                    self.reader.read(text, source: "speed test", quiet: true)
                    for (t, mode) in [(2.0, Reader.SpeedMode.slow), (11, .normal), (13, .boost), (17, .normal)] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.reader.setSpeedMode(mode, quiet: true) }
                    }
                    for k in 1...36 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) * 0.5) {
                            Log.write("speed-test t=\(Double(k) * 0.5): \(self.reader.debugSpeedState)")
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 18.5) {
                        self.reader.stop()
                        self.reader.testMuted = Self.isSecondCopy
                    }
                } }
            case "--settings":
                openSettings(tab: SettingsTab(rawValue: value) ?? .howTo)
            case "--insights-test":
                // Records two pretend readings into the given file, then loads it back.
                let url = URL(fileURLWithPath: value)
                let store = InsightsStore(saving: true, file: url)
                let words = ["One two three four five.", "Six seven eight nine ten.", "Eleven twelve."]
                store.begin(source: "web text markers", parts: words, startAt: 0)
                store.speaking(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    store.end(index: 3, speed: 2.4)
                    store.begin(source: "notification", parts: words, startAt: 1)
                    store.speaking(true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        store.skipped()
                        store.end(index: 2, speed: 2.4)
                        store.begin(source: "cue", parts: ["Done."], startAt: 0)
                        store.end(index: 1, speed: 2.4)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            let again = InsightsStore(saving: true, file: url)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                Log.write("insights-test: kept \(store.records.count), loaded back \(again.records.count): " + again.records.map {
                                    "\($0.kind.rawValue)/\($0.app) \($0.words)/\($0.totalWords) words \(String(format: "%.1f", $0.seconds)) s finished=\($0.finished) skips=\($0.skips)"
                                }.joined(separator: "; "))
                            }
                        }
                    }
                }
            case "--render-insights":
                // Offscreen render of the Insights page with made-up data (no window opens).
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.insights.debugFill()
                    let cal = Calendar.current
                    for (name, day, hour) in [("insights", nil as Date?, nil as Int?),
                                              ("insights-hover", cal.date(byAdding: .day, value: -2, to: cal.startOfDay(for: Date())), 22 as Int?)] {
                        let view = InsightsTab(scrolling: false, hoverDay: day, hoverHour: hour)
                            .environmentObject(self.insights).environmentObject(self.listeningQueue).environmentObject(self.settings)
                            .frame(width: 760).background(Color(nsColor: .windowBackgroundColor))
                        let r = ImageRenderer(content: view)
                        r.scale = 2
                        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(value)/\(name).png"))
                        }
                    }
                    Log.write("render-insights: done")
                }
            case "--render-settings":
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.renderSettings(to: value) }
            case "--margin-test":
                // "App": pretends to tap in the empty margin left of the text visible in
                // that app, level with a word. Page text only: no pointer, no sound.
                let grabber = self.grabber
                guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == value }) else { break }
                Task.detached {
                    TextGrabber.testHitPID = app.processIdentifier
                    defer { TextGrabber.testHitPID = nil }
                    grabber.enableWebAccessibility(pid: app.processIdentifier)
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    var good = 0, bad = 0, slowest = 0.0
                    let words = grabber.visibleWords(pid: app.processIdentifier, every: 9).prefix(200)
                    // Words of the chat's own column: the one most lines are in.
                    let lefts = Dictionary(grouping: words.compactMap { w in grabber.elementForTest(at: w.0).flatMap { grabber.frameForTest($0) }.map { Int($0.minX) } }, by: { $0 })
                    guard let left = lefts.max(by: { $0.value.count < $1.value.count })?.key else { Log.write("margin-test: no text"); return }
                    for (point, word, _) in words where point.x > CGFloat(left) && point.x < CGFloat(left) + 560 {
                        guard good + bad < 12, let direct = await grabber.grab(.paragraph, at: point), direct.source == "web text markers" else { continue }
                        let t = Date()
                        // As a double tap would: dropped before the screen is read.
                        let tap = CGPoint(x: CGFloat(left) - 130, y: point.y)
                        let look = Task { await grabber.grab(.paragraph, at: tap) }
                        let stop = Task { try? await Task.sleep(nanoseconds: 700_000_000); look.cancel() }
                        let g = await look.value
                        stop.cancel()
                        slowest = max(slowest, Date().timeIntervalSince(t))
                        if let g, g.source == "web text markers", normalizedWord(g.text) == normalizedWord(direct.text) { good += 1 } else {
                            bad += 1
                            Log.write("margin-test: level with “\(word)” in “\(direct.text.prefix(50))” gave \(g?.source ?? "nothing") “\(g?.text.prefix(50) ?? "")”")
                        }
                    }
                    Log.write("margin-test: \(good) of \(good + bad) margin taps read the text level with them (text starts at x \(left)); slowest \(Int(slowest * 1000)) ms")
                }
            case "--duck-test":
                // "seconds": a muted reading while turning other audio down takes that long
                // ("0": really sets it up, at full volume, so nothing changes to the ear).
                waitForEngine {
                    let r = self.reader!
                    r.testMuted = true
                    r.testDucking = true
                    r.ducker.testAlways = value == "0"
                    r.ducker.testSlow = Double(value) ?? 0
                    self.settings.duckLevel = 1
                    self.settings.mediaPolicy = .duck
                    self.audio.testVirtualOutput = true
                    var worst = 0.0, last = Date()
                    let t = Timer(timeInterval: 0.02, repeats: true) { _ in worst = max(worst, Date().timeIntervalSince(last)); last = Date() }
                    RunLoop.main.add(t, forMode: .common)
                    Log.write("duck-test: reading")
                    last = Date()
                    r.read("The first sentence is here. The second one follows it, and the third ends the test.", source: "muted test", quiet: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                        t.invalidate()
                        r.stop()
                        Log.write("duck-test: the app was never held up for more than \(Int(worst * 1000)) ms")
                    }
                }
            case "--say":
                waitForEngine { self.reader.read(value, source: "--say") }
            case "--media-test":
                // Silent: what counts as playing, and how loud it really is. Presses nothing.
                Task.detached {
                    Log.write("media-test: audio recording permission \(MediaControl.audioCaptureAllowed() ? "granted" : "not granted")")
                    let open = MediaControl.playingProcesses()
                    let peak = MediaControl.peakLevel(of: open.map(\.object))
                    Log.write("media-test: open streams \(open.map(\.id)), peak \(peak.map { String(format: "%.4f", $0) } ?? "couldn't listen")")
                    Log.write("media-test: would pause \(MediaControl.audibleApps())")
                }
            case "--probe-suite":
                // "App": taps known spots on Tests/pages/simple.html (open in that app)
                // and checks where each word's highlight lands. Plays nothing.
                let grabber = self.grabber
                var app = value.isEmpty ? "Claude" : value
                if app.hasSuffix("+ocr") { app = String(app.dropLast(4)); TextGrabber.debugForceOCR = true }
                var ownWindow: NSWindow?
                if app == "own" {
                    // Earshot's own window with the test page in WebKit (Safari's engine),
                    // shown without taking focus, closed when done.
                    let w = NSWindow(contentRect: NSRect(x: 40, y: 80, width: 760, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
                    w.title = "Earshot highlight test"
                    let web = WKWebView(frame: w.contentView!.bounds)
                    web.autoresizingMask = [.width, .height]
                    w.contentView?.addSubview(web)
                    let page = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                        .appendingPathComponent("../../Tests/pages/simple.html").standardized
                    web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
                    w.orderFrontRegardless()
                    ownWindow = w
                }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                Task.detached {
                    if app == "own" { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                    defer { if app == "own" { DispatchQueue.main.async { ownWindow?.close() } } }
                    guard let pid = app == "own" ? ownPID : NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == app })?.processIdentifier else {
                        Log.write("probe-suite: \(app) isn't running"); return
                    }
                    grabber.enableWebAccessibility(pid: pid)
                    TextGrabber.testHitPID = pid
                    // (needle, where to tap: fraction across the line or "gap below", expected start)
                    let cases: [(String, String, String)] = [
                        ("The first paragraph is short", "0.02", "The first paragraph"),
                        ("The second paragraph talks", "0.5", "The second paragraph"),
                        ("The second paragraph talks", "end", "The second paragraph"),
                        ("The third paragraph has", "0.3", "The third paragraph"),
                        ("The second item in a list", "0.1", "The second item"),
                        ("The fifth paragraph closes", "0.9", "The fifth paragraph"),
                        ("The first paragraph is short", "gap", "The first paragraph"),
                        ("The fifth paragraph closes", "left", "The fifth paragraph"),
                    ]
                    var good = 0
                    for (needle, at, expect) in cases {
                        var found = grabber.findText(needle, pid: pid)
                        for _ in 0..<10 where found == nil {
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            found = grabber.findText(needle, pid: pid)
                        }
                        guard let f = found else { Log.write("probe-suite: “\(needle)” not on screen"); continue }
                        let p: CGPoint = switch at {
                        case "end": CGPoint(x: f.maxX - 3, y: f.maxY - 6)
                        case "gap": CGPoint(x: f.minX + 40, y: f.maxY + 2)
                        case "left": CGPoint(x: f.minX - 12, y: f.midY)
                        default: CGPoint(x: f.minX + f.width * (Double(at) ?? 0.5), y: f.minY + 8)
                        }
                        let g = await grabber.grab(.paragraph, at: p)
                        let raw = g?.text ?? ""
                        let text = raw.hasPrefix("• ") ? String(raw.dropFirst(2)) : raw
                        var boxes: [CGRect] = []
                        if let loc = g?.locator {
                            for w in text.split(separator: " ") { if let b = loc.locate(String(w), next: "") { boxes.append(b) } }
                        }
                        let words = text.split(separator: " ").count
                        let block = boxes.isEmpty ? nil : boxes.dropFirst().reduce(boxes[0]) { $0.union($1) }
                        // The highlight is right when every box sits inside the paragraph that was read.
                        let placed = text.hasPrefix(expect) && boxes.count == words && block.map { abs($0.minY - f.minY) < 30 } == true
                        // Nothing after the reply: no buttons, no message box.
                        let after = g?.after ?? ""
                        let leaked = ["enable India", "Shiva will", "Draft message", "Type /"].filter { after.contains($0) }
                        if needle.hasPrefix("The fifth") { Log.write("probe-suite: after the fifth paragraph: “\(after.prefix(120))”\(leaked.isEmpty ? "" : " — LEAKED \(leaked)")") }
                        let ok = placed && leaked.isEmpty
                        if ok { good += 1 }
                        Log.write("probe-suite: \(ok ? "OK  " : "FAIL") tap \(at) on “\(needle)” → \(g?.source ?? "nothing") “\(text.prefix(40))” — \(boxes.count)/\(words) words placed, first at y \(Int(boxes.first?.minY ?? -1)) (text at y \(Int(f.minY)))")
                    }
                    Log.write("probe-suite: \(good) of \(cases.count) right")
                    TextGrabber.testHitPID = nil
                }
            case "--probe-hit":
                // "App|fx,fy": grabs a paragraph at that fraction of the app's window
                // (hit-testing that app even when it's behind), then locates its words.
                if value.hasSuffix("+ocr") { TextGrabber.debugForceOCR = true }
                let bits = value.replacingOccurrences(of: "+ocr", with: "").components(separatedBy: "|")
                let fr = (bits.count > 1 ? bits[1] : "0.6,0.45").components(separatedBy: ",").compactMap { Double($0) }
                let grabber = self.grabber
                Task.detached {
                    guard let (pid, w) = grabber.windowFrame(inApp: bits[0]) else { Log.write("probe-hit: no window"); return }
                    TextGrabber.testHitPID = pid
                    let p = CGPoint(x: w.minX + w.width * fr[0], y: w.minY + w.height * fr[1])
                    Log.write("probe-hit: window \(w), point \(p)")
                    Log.write("probe-hit diagnose: \(grabber.diagnose(at: p))")
                    Log.write("probe-hit report: \(grabber.hitReport(at: p))")
                    Log.write("probe-hit tree:\n\(grabber.treeReport(at: p))")
                    let g = await grabber.grab(.paragraph, at: p)
                    Log.write("probe-hit: source=\(g?.source ?? "nil") frame=\(String(describing: g?.frame)) text=\(g?.text.prefix(300) ?? "")")
                    Log.write("probe-hit: text after ends with “\(g?.after?.suffix(160) ?? "")”")
                    if let loc = g?.locator, let text = g?.text {
                        var ok = 0, miss = 0, firstBox: CGRect?
                        var boxes: [String] = []
                        for w in text.split(separator: " ").prefix(40) {
                            if let b = loc.locate(String(w), next: "") {
                                ok += 1; if firstBox == nil { firstBox = b }
                                boxes.append("\(w)@\(Int(b.minX)),\(Int(b.minY)),\(Int(b.width))")
                            } else { miss += 1 }
                        }
                        Log.write("probe-hit boxes: \(boxes.joined(separator: " "))")
                        if let r = loc as? TextRunLocator { Log.write("probe-hit runs: \(r.debugRuns)"); Log.write("probe-hit cover: \(r.debugCover(view: w))") }
                        Log.write("probe-hit: locate \(ok) found, \(miss) missed, first box \(String(describing: firstBox)); \(loc.debugView)")
                        // Where the boxes are relative to the tap: far off means a wrong highlight.
                        let ys = boxes.compactMap { $0.split(separator: "@").last?.split(separator: ",").dropFirst().first.flatMap { Double($0) } }
                        let off = ys.map { abs($0 - p.y) }
                        Log.write("probe-hit: highlight check — first word \(Int(ys.first.map { $0 - p.y } ?? .nan)) px from the tap, \(off.filter { $0 > 250 }.count) of \(ys.count) words more than 250 px away")
                    }
                    TextGrabber.testHitPID = nil
                }
            case "--probe", "--probe-app":
                let unit: GrabUnit = parts[0] == "--probe" ? GrabUnit(rawValue: value) ?? .paragraph : .paragraph
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    let p = parts[0] == "--probe-app" ? self.grabber.samplePoint(inApp: value) ?? .zero : TextGrabber.pointer
                    let grabber = self.grabber
                    Task.detached {
                        Log.write("probe diagnose: \(grabber.diagnose(at: p))")
                        let g = await grabber.grab(unit, at: p)
                        Log.write("probe \(unit.rawValue) at \(p): source=\(g?.source ?? "nil") frame=\(String(describing: g?.frame))\n---\n\(g?.text.prefix(1500) ?? "")\n---")
                    }
                }
            default:
                break
            }
        }
    }

    /// Logs what "read from the START paragraph to the end" would read in a
    /// test page opened in the named browser (see scripts/extract-test.sh).
    private func extractTest(app: String) {
        DispatchQueue.global().async {
            var found: AXUIElement?
            for _ in 0..<5 where found == nil {  // the browser builds its tree after the first ask
                found = self.grabber.findText(inApp: app, needle: "START")
                if found == nil { sleep(1) }
            }
            guard let el = found else { Log.write("extract-test: START not found"); return }
            let n = self.grabber.blockNeighbours(of: el)
            Log.write("extract-test after START:\n" + (n?.after ?? "nil"))
        }
    }

    private func waitForEngine(_ then: @escaping () -> Void, tries: Int = 40) {
        if kokoro.status == .ready || tries == 0 || kokoro.status == .notInstalled { then(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.waitForEngine(then, tries: tries - 1) }
    }

    // MARK: README demo recording (--demo-record)

    static let demoBody = """
    Earshot reads whatever is on your screen in a natural voice, straight into your headphones. \
    Every word is highlighted as it is spoken, and the page scrolls by itself, like a teleprompter.
    What you are hearing is Kokoro, a small neural voice running entirely on this Mac. \
    It is reading at two point four times its natural pace, and it still sounds like this.
    """

    private func demoRecord(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let title = "Earshot"
        let body = Self.demoBody
        // The sample document window.
        let rect = NSRect(x: 320, y: 300, width: 840, height: 480)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Sample"
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .white
        let tv = NSTextView(frame: NSRect(origin: .zero, size: rect.size))
        tv.isEditable = false
        tv.backgroundColor = .white
        tv.textContainerInset = NSSize(width: 56, height: 44)
        tv.autoresizingMask = [.width, .height]
        let doc = NSMutableAttributedString()
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.paragraphSpacing = 16
        doc.append(NSAttributedString(string: title + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: NSColor.black, .paragraphStyle: titleStyle]))
        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = 7
        bodyStyle.paragraphSpacing = 14
        doc.append(NSAttributedString(string: body, attributes: [
            .font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor(white: 0.12, alpha: 1), .paragraphStyle: bodyStyle]))
        tv.textStorage?.setAttributedString(doc)
        window.contentView = tv
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        let full = tv.string
        let bodyStart = (full as NSString).range(of: body).location

        Task { @MainActor in
            // Record just this window's screen region.
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first else { Log.write("demo: no display"); return }
            let f = window.frame
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(x: f.minX, y: CGFloat(display.height) - f.maxY, width: f.width, height: f.height)
            config.width = Int(f.width) * 2
            config.height = Int(f.height) * 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.showsCursor = false
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
            let recConfig = SCRecordingOutputConfiguration()
            let movie = dir.appendingPathComponent("demo.mov")
            try? FileManager.default.removeItem(at: movie)
            recConfig.outputURL = movie
            recConfig.videoCodecType = .h264
            let rec = SCRecordingOutput(configuration: recConfig, delegate: self.demoDelegate)
            do {
                try stream.addRecordingOutput(rec)
                try await stream.startCapture()
            } catch {
                Log.write("demo: capture failed to start: \(error)")
                return
            }
            self.demoStream = stream

            // Find our own text view and read the body, muted, with the highlight.
            try? await Task.sleep(for: .seconds(1.2))
            let root = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
            func findTextArea(_ e: AXUIElement) -> AXUIElement? {
                var r: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                if (r as? String) == "AXTextArea" { return e }
                var k: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &k)
                for c in k as? [AXUIElement] ?? [] { if let found = findTextArea(c) { return found } }
                return nil
            }
            guard let el = findTextArea(root) else { Log.write("demo: no text view"); return }
            let loc = self.grabber.textViewLocator(el, text: full, start: bodyStart)
            self.reader.testMuted = true
            Log.write(String(format: "demo: read called at %.3f", Date().timeIntervalSince1970))
            self.reader.read(body, source: "demo", quiet: true, locator: loc, onFinish: {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    try? await self.demoStream?.stopCapture()
                    self.demoStream = nil
                    self.reader.testMuted = Self.isSecondCopy
                    Log.write("demo: saved \(movie.path)")
                }
            }, onInterrupt: nil)
        }
    }

    /// The page's text in a pane on the right, with a second scrolling pane on the left.
    private static let twoPanes = """
        (() => { const html = document.body.innerHTML, pane = 'position:fixed;top:0;bottom:0;overflow-y:scroll;';
          document.body.innerHTML = `<div class="pane" style="${pane}left:0;width:200px">` + '<p>Another chat in the list</p>'.repeat(80)
            + `</div><div class="pane" style="${pane}left:210px;right:0">` + html + '</div>';
          return 1; })()
        """

    /// Another chat in the same place, which shares some words with the one being read.
    private static let otherChat = """
        (() => { window.kept = document.body.innerHTML; window.keptY = scrollY;
          const words = document.body.innerText.split(/\\s+/).slice(0, 400);
          document.body.innerHTML = Array.from({length: 60}, (_, i) =>
            '<p>Reply ' + i + ' about something else, ' + words.slice(i * 6, i * 6 + 4).join(' ') + ', which another chat could say too.</p>').join('');
          scrollTo(0, 300); return 1; })()
        """

    /// Throws the page's text away and builds it again every 4 seconds, as chat
    /// apps do when their message list redraws. `blank`: seconds without text in between.
    private static func rebuildPage(_ web: WKWebView, blank: Double) {
        for t in stride(from: 4.0, through: 20.0, by: 4.0) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                web.evaluateJavaScript("""
                    (() => { const y = scrollY, html = document.body.innerHTML;
                      document.body.innerHTML = '<main><p>Loading</p></main>';
                      setTimeout(() => { document.body.innerHTML = html; scrollTo(0, y); }, \(Int(blank * 1000)));
                      return 1; })()
                    """) { _, _ in Log.write("follow-own: page rebuilt") }
            }
        }
    }
    #endif
}

#if TEST_COMMANDS
private var demoStreamKey: UInt8 = 0

extension AppDelegate {
    fileprivate var demoStream: SCStream? {
        get { objc_getAssociatedObject(self, &demoStreamKey) as? SCStream }
        set { objc_setAssociatedObject(self, &demoStreamKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }
    fileprivate var demoDelegate: DemoRecordingDelegate { DemoRecordingDelegate.shared }
}

/// Logs when ScreenCaptureKit actually starts writing frames, so the demo's
/// audio can be placed at the right moment when muxing.
final class DemoRecordingDelegate: NSObject, SCRecordingOutputDelegate {
    static let shared = DemoRecordingDelegate()
    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Log.write(String(format: "demo: recording started at %.3f", Date().timeIntervalSince1970))
    }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        Log.write("demo: recording failed: \(error)")
    }
}
#endif
