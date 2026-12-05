import AppKit
import EarshotCore

/// Auto-read: once a second, compares the text of the page you're looking at
/// (or a page you pinned) with what it was, waits for changes to settle so a
/// streaming reply is complete, then reads what's new.
@MainActor
final class PageWatcher: ObservableObject {
    /// The window pinned with "Auto-read this page", if any.
    @Published private(set) var pinnedTitle: String?
    /// Host of the last page seen in another app (for "Add current site").
    @Published private(set) var lastHost: String?

    private let settings: Settings
    private let reader: Reader
    private let grabber: TextGrabber
    private let queue = DispatchQueue(label: "earshot.autoread")
    private var timer: Timer?
    private var busy = false

    private var pinned: (pid: pid_t, window: AXUIElement)?
    private var windowID: Int?
    private var key: String?
    private var baseline: String?
    private var latest = ""
    private var lastChange = Date.distantPast
    private var changeStart: Date?
    private var navigated = false
    private var lastTyped: String?
    private var waiting: (text: String, source: String)?

    /// Auto-read is held until this time ("Pause auto-read for an hour").
    @Published private(set) var pausedUntil: Date?
    var isPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }

    func pause(minutes: Int) {
        pausedUntil = Date().addingTimeInterval(Double(minutes) * 60)
        waiting = nil
        stopAutoReading()
        reader.flash("Auto-read paused for \(minutes >= 60 ? "\(minutes / 60) hour\(minutes >= 120 ? "s" : "")" : "\(minutes) minutes")")
    }

    func resume() {
        pausedUntil = nil
        reader.flash("Auto-read is back on")
    }

    /// Switches auto-read on or off everywhere, stopping what it is reading.
    func toggleEnabled() {
        settings.autoReadEnabled.toggle()
        pausedUntil = nil
        if !settings.autoReadEnabled {
            waiting = nil
            stopAutoReading()
        }
        reader.flash(settings.autoReadEnabled ? "Auto-read is on" : "Auto-read is off")
        Log.write("auto-read: switched \(settings.autoReadEnabled ? "on" : "off")")
    }

    var isEnabled: Bool { settings.autoReadEnabled }

    /// True while the reader is busy with something auto-read started.
    @Published private(set) var readingAuto = false

    func debugShowNudge() { readingAuto = true }

    /// The chat in the given app's front window, read on the watcher's own
    /// queue (the page caches aren't safe from two threads).
    func latestReply(pid: pid_t, then: @escaping (TextGrabber.ChatState?) -> Void) {
        let grabber = self.grabber
        queue.async {
            _ = grabber.enableWebAccessibility(pid: pid)
            var chat = grabber.pageSnapshot(pid: pid)?.chat
            if chat == nil {
                // A window seen for the first time needs a moment to expose its page.
                usleep(450_000)
                chat = grabber.pageSnapshot(pid: pid)?.chat
            }
            DispatchQueue.main.async { then(chat) }
        }
    }

    /// Stops what auto-read is reading now (it counts as heard).
    func stopAutoReading() {
        guard readingAuto, reader.isActive else { return }
        reader.stop()
    }

    // Chats with a message list of their own (Claude): only the final message
    // of a finished reply is read, once.
    private var chatSeen: [String: String] = UserDefaults.standard.dictionary(forKey: "autoReadChatSeen") as? [String: String] ?? [:]
    /// The final message on screen and since when it has held still.
    private var steady: (session: String, hash: String, since: Date)?
    private var staleHash: String?
    private var switchedAt = Date.distantPast
    /// How old a finished reply may be (when the chat shows its age) and still
    /// be read when its session is opened.
    private let chatFreshMinutes = 12 * 60

    private let settle: TimeInterval = 1.5
    private let streamingCap: TimeInterval = 45

    /// Test rig: watch this app whether or not it's in front, and only log
    /// what would be read (nothing is spoken, nothing is saved).
    private let testApp: String?
    /// Test rig, live: really read (the test copy's reader is muted) instead of only logging.
    private let testLive: Bool
    private var isTest: Bool { testApp != nil }
    private var dryRun: Bool { testApp != nil && !testLive }
    private let startedAt = Date()
    private var ticks = 0

    init(settings: Settings, reader: Reader, grabber: TextGrabber, testApp: String? = nil, testLive: Bool = false) {
        self.testLive = testLive
        self.settings = settings
        self.reader = reader
        self.grabber = grabber
        self.testApp = testApp
        if testApp != nil { chatSeen = [:] }
    }

    func start() {
        // A chat's finished reply should start within a moment of opening its
        // session: four checks a second for a few seconds after you switch
        // app, window or session, two a second in a chat otherwise, and one
        // a second on ordinary pages.
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// The reply auto-read is reading aloud now.
    private var auto: (session: String, hash: String)?
    /// That reading was cut because you left its session (so it isn't "heard").
    private var leftSession = false
    /// The session on screen, and its finished reply if it has one.
    private var chatSession: String?
    private var current: (session: String, final: String, hash: String)?
    private var lastChat = Date.distantPast
    private var lastNote = ""
    private var costs: [Int] = []
    /// Dry run: a pretend reading (its length follows the text) so the whole
    /// flow (start, leave, come back, finish) runs without a sound.
    private var fakeUntil = Date.distantPast
    private var readerActive: Bool { dryRun ? Date() < fakeUntil : reader.isActive }
    private func stopReader() { if dryRun { fakeUntil = .distantPast } else { reader.stop() } }
    /// A reply that couldn't be played (no headphones): tried again every few seconds.
    private var failed: (hash: String, at: Date)?
    private var fastUntil = Date.distantPast
    private var lastFront: pid_t?
    /// The session on screen was seen working during this visit.
    private var sawRunning = false

    private func note(_ message: String) {
        guard message != lastNote else { return }
        lastNote = message
        Log.write((isTest ? "auto-read-test: " : "auto-read: ") + message)
    }

    private func markSeen(_ session: String, _ hash: String) {
        chatSeen[session] = hash
        if chatSeen.count > 300 { chatSeen = [session: hash] }
        if !isTest { UserDefaults.standard.set(chatSeen, forKey: "autoReadChatSeen") }
    }

    /// You started reading something yourself. If it's the reply auto-read
    /// was about to read (or is reading), that reply counts as heard.
    func userRead(_ text: String) {
        waiting = nil
        guard let c = current else { return }
        func norm(_ t: String) -> String { String(t.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        let probe = String(norm(TextPrep.clean(c.final, options: settings.textOptions)).prefix(60))
        if probe.count >= 20, norm(text).contains(probe) {
            markSeen(c.session, c.hash)
            note("you read this reply yourself; not reading it again")
        }
    }

    /// Starts or stops auto-reading the front window, whatever site it is.
    func togglePin() {
        if pinned != nil {
            pinned = nil
            pinnedTitle = nil
            reset()
            reader.flash("Stopped auto-reading this page")
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &win) == .success, let win else {
            reader.flash("No window to watch")
            return
        }
        pinned = (app.processIdentifier, win as! AXUIElement)
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &title)
        pinnedTitle = (title as? String).flatMap { $0.isEmpty ? nil : $0 } ?? app.localizedName
        reset()
        reader.flash("Auto-reading new text on this page")
    }

    private func reset() {
        key = nil
        baseline = nil
        windowID = nil
        changeStart = nil
        navigated = false
    }

    private func tick() {
        // Something we held back while you were listening to something else.
        if let w = waiting, !reader.isActive {
            waiting = nil
            readingAuto = reader.read(w.text, source: w.source, quiet: true)
        }
        ticks += 1
        if !readerActive, readingAuto {
            readingAuto = false
            // The auto-read ended: heard (or stopped by you), unless it was cut
            // because you moved to another session; then it's still unread.
            if let a = auto, !leftSession {
                markSeen(a.session, a.hash)
                note("…\(a.session.suffix(6)): reading ended, reply counts as heard")
            }
            auto = nil
            leftSession = false
        }
        guard !busy, !isPaused, AXIsProcessTrusted(), pinned != nil || settings.autoReadEnabled || isTest else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if front != lastFront { lastFront = front; fastUntil = Date().addingTimeInterval(3) }
        if Date() > fastUntil {
            let chatting = Date().timeIntervalSince(lastChat) <= 5
            if ticks % (chatting ? 2 : 4) != 0 { return }
        }
        let target: (pid_t, AXUIElement?)
        if let testApp {
            let apps = NSWorkspace.shared.runningApplications.filter { $0.localizedName == testApp }
            guard let app = apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first else { return }
            target = (app.processIdentifier, nil)
        } else if let pinned {
            target = (pinned.pid, pinned.window)
        } else {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            target = (app.processIdentifier, nil)
        }
        busy = true
        let grabber = self.grabber
        let rules = settings.autoReadRules
        let isPinned = pinned != nil
        queue.async {
            // Only read the page when a rule covers this site or app: fetching a
            // whole page every second makes long pages (and the app) stutter.
            if !isPinned {
                let id = grabber.pageIdentity(pid: target.0)
                if id == nil || AutoReadRule.match(rules, host: id?.host, app: id?.app ?? "") == nil {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.busy = false
                            if let host = id?.host { self.lastHost = host }
                            self.reset()
                        }
                    }
                    return
                }
            }
            let t0 = Date()
            let snap = grabber.pageSnapshot(pid: target.0, window: target.1)
            let cost = Int(Date().timeIntervalSince(t0) * 1000)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.busy = false
                    self.costs.append(cost)
                    if self.costs.count >= 20 {
                        if self.isTest { Log.write("auto-read-test: check cost ms \(self.costs.map(String.init).joined(separator: " "))") }
                        self.costs = []
                    }
                    self.process(snap)
                }
            }
        }
    }

    private func process(_ snap: TextGrabber.PageSnapshot?) {
        guard let snap else {
            if dryRun { note("no window to read (another desktop?)") }
            if pinned != nil {
                pinned = nil
                pinnedTitle = nil
                reader.flash("The auto-read page closed")
            }
            reset()
            return
        }
        if snap.host != nil { lastHost = snap.host }
        let rule: AutoReadRule? = pinned != nil
            ? AutoReadRule(pattern: "pinned", enabled: true, newContent: true, newPage: .nothing)
            : AutoReadRule.match(settings.autoReadRules, host: snap.host, app: snap.app)
        guard let rule else { reset(); return }
        if let t = snap.typed { lastTyped = t }
        if let chat = snap.chat {
            lastChat = Date()
            processChat(chat, session: snap.key, rule: rule)
            // Keep the plain watcher's view current without reading from it.
            windowID = snap.windowID; key = snap.key; baseline = snap.text; latest = snap.text
            changeStart = nil; navigated = false
            return
        }
        if snap.chatAppOther {
            // Settings or another non-conversation page of a chat app: keep
            // up with it silently.
            windowID = snap.windowID; key = snap.key; baseline = snap.text; latest = snap.text
            changeStart = nil; navigated = false
            return
        }

        let now = Date()
        if snap.windowID != windowID {
            // Switched windows or apps: take the page as it is, read nothing.
            windowID = snap.windowID
            key = snap.key
            baseline = snap.text
            latest = snap.text
            changeStart = nil
            navigated = false
            return
        }
        if snap.key != key {
            key = snap.key
            navigated = true
            changeStart = now
            lastChange = now
            latest = snap.text
            return
        }
        if snap.text != latest {
            latest = snap.text
            lastChange = now
            if changeStart == nil { changeStart = now }
        }
        guard let started = changeStart, now.timeIntervalSince(lastChange) >= settle || now.timeIntervalSince(started) >= streamingCap else { return }
        changeStart = nil

        if navigated {
            navigated = false
            baseline = latest
            newPage(latest, action: rule.newPage)
            return
        }
        guard let old = baseline else { baseline = latest; return }
        baseline = latest
        switch TextDiff.change(from: old, to: latest) {
        case .inserted(let added):
            guard rule.newContent else { return }
            let cleaned = TextPrep.clean(added, options: settings.textOptions)
            guard let text = TextDiff.speakable(cleaned, typed: lastTyped) else { return }
            if snap.typed == nil { lastTyped = nil }
            Log.write("auto-read: \(text.count) new chars on \(snap.host ?? snap.app)")
            speak(text, source: "auto-read")
        case .replaced:
            // An in-page navigation (single-page apps change content without a new URL).
            newPage(latest, action: rule.newPage)
        case .none:
            break
        }
    }

    /// A chat's latest reply. Its final message is read once the session has
    /// stopped working: straight away if it finished while you watched, or
    /// when you open its session. Nothing is read while it's still being
    /// worked on. Moving to another session stops the reading; that reply
    /// stays unread and carries on from the same sentence when you come back.
    private func processChat(_ chat: TextGrabber.ChatState, session: String, rule: AutoReadRule) {
        let short = String(session.suffix(6))
        let now = Date()
        if session != chatSession {
            // The message list can lag a moment behind the switch: don't take
            // the old session's reply for this one's.
            staleHash = steady?.hash
            switchedAt = now
            fastUntil = now.addingTimeInterval(3)
            sawRunning = false
            chatSession = session
            steady = nil
            current = nil
            if isTest { note("…\(short): opened") }
            if let a = auto, a.session != session, readerActive, readingAuto {
                leftSession = true
                note("left session …\(a.session.suffix(6)) while its reply was being read; stopped, kept unread")
                stopReader()
            }
        }
        guard rule.newContent else { return }
        if chat.running == true {
            sawRunning = true
            steady = nil
            current = nil
            note("…\(short): still working, nothing to read")
            return
        }
        guard !chat.final.isEmpty else {
            steady = nil
            current = nil
            note("…\(short): no reply to read yet" + (dryRun ? " — ends: \(chat.tail)" : ""))
            return
        }
        let hash = ResumePlaces.key(for: [chat.final])
        if hash == staleHash, now.timeIntervalSince(switchedAt) < 3 { return }
        staleHash = nil
        // The same final message must hold still: a moment when the app says
        // the session is idle, a few seconds when it doesn't say.
        if steady?.session != session || steady?.hash != hash {
            steady = (session, hash, now)
            fastUntil = max(fastUntil, now.addingTimeInterval(1.5))
        }
        current = (session, chat.final, hash)
        if chatSeen[session] == hash { note("…\(short): reply already heard"); return }
        if let a = auto, a.session == session, a.hash == hash { return }  // being read now
        let held = now.timeIntervalSince(steady?.since ?? now)
        // Opened on a finished session: two looks are enough. A reply that
        // finished while you watched gets a second, in case the "working"
        // mark only blinked off between two steps.
        // (Also a second when the text changed without a switch: the app can
        // show the next session's messages a moment before its address.)
        let justOpened = now.timeIntervalSince(switchedAt) < 1.5
        guard held >= (chat.running == nil ? 3 : sawRunning || !justOpened ? 1 : 0.2) else {
            if dryRun { Log.write("auto-read-test: …\(short): holding, running=\(chat.running.map(String.init) ?? "unknown") sawRunning=\(sawRunning) held=\(Int(held * 1000)) ms hash=\(hash.prefix(6))") }
            return
        }
        // What was on screen the moment Earshot started isn't news.
        if now.timeIntervalSince(startedAt) < 4, !isTest {
            markSeen(session, hash)
            note("…\(short): reply was already on screen at launch, not read")
            return
        }
        if let age = chat.age, age > chatFreshMinutes {
            markSeen(session, hash)
            note("…\(short): reply finished \(age) min ago, too old to read")
            return
        }
        // You're listening to something you started: wait, then look again.
        if readerActive, !readingAuto { note("…\(short): waiting for your reading to end"); return }
        if let f = failed, f.hash == hash, now.timeIntervalSince(f.at) < 3 { return }
        // No headphones: wait for them without preparing the text each time
        // (looked at once a second; it starts as soon as they connect).
        if !dryRun, !reader.canPlayNow {
            if failed?.hash != hash { note("…\(short): reply ready, waiting for headphones") }
            failed = (hash, now.addingTimeInterval(-2))
            return
        }
        let cleaned = TextPrep.clean(chat.final, options: settings.textOptions)
        guard let text = TextDiff.speakable(cleaned, typed: nil) else { markSeen(session, hash); return }
        let took = Int(now.timeIntervalSince(switchedAt) * 1000)
        if readerActive { stopReader() }  // an older auto-read; the session on screen wins
        let started: Bool
        if dryRun {
            fakeUntil = now.addingTimeInterval(Double(text.count) / 150)
            started = true
            // The follow-along highlight: are the first and last words found on the page?
            let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
            let probe = Array(words.prefix(8)) + Array(words.suffix(4))
            let locator = chat.locator
            queue.async {
                guard let locator else { Log.write("auto-read-test: …\(short): highlight: NO locator"); return }
                var found = 0
                var first: CGRect?
                for (i, w) in probe.enumerated() {
                    if let r = locator.locate(w, next: i + 1 < probe.count ? probe[i + 1] : "") { found += 1; if first == nil { first = r } }
                }
                let area = locator.visibleArea()
                Log.write("auto-read-test: …\(short): chat column \(area.map { "x \(Int($0.minX))–\(Int($0.maxX)), y \(Int($0.minY))–\(Int($0.maxY))" } ?? "-")")
                Log.write("auto-read-test: …\(short): highlight: \(found) of \(probe.count) words found, first at \(first.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-")")
            }
            note("…\(short): WOULD READ \(text.count) chars, \(took) ms after opening: “\(text.prefix(60).replacingOccurrences(of: "\n", with: " "))”…“\(text.suffix(40).replacingOccurrences(of: "\n", with: " "))”")
        } else {
            started = reader.read(text, source: "auto-read reply", quiet: true, locator: chat.locator)
        }
        if started {
            failed = nil
            readingAuto = true
            auto = (session, hash)
            leftSession = false
            if !dryRun {
                note("…\(short): reading finished reply, \(text.count) chars, \(took) ms after it showed")
                if let locator = chat.locator {
                    queue.async {
                        let area = locator.visibleArea()
                        Log.write("auto-read: follows the words inside \(area.map { "x \(Int($0.minX))–\(Int($0.maxX)), y \(Int($0.minY))–\(Int($0.maxY))" } ?? "the whole page")")
                    }
                } else { Log.write("auto-read: no word positions for this reply (no highlight)") }
            }
        } else {
            if failed?.hash != hash { note("…\(short): reply ready but can't play now (no headphones?); trying again every few seconds") }
            failed = (hash, now)
        }
    }

    private func newPage(_ text: String, action: NewPageAction) {
        let main = TextPrep.mainContent(TextPrep.clean(text, options: settings.textOptions))
        switch action {
        case .nothing:
            return
        case .firstParagraph:
            guard let first = main.components(separatedBy: "\n").first(where: { $0.count >= 100 }) else { return }
            Log.write("auto-read: first paragraph of new page (\(first.count) chars)")
            speak(first, source: "auto-read page")
        case .summary:
            guard main.count > 300 else { speak(main, source: "auto-read page"); return }
            Task {
                guard let s = await Summarizer.summarizePage(main, progress: { _, _ in }) else { return }
                speak(s, source: "auto-read summary")
            }
        }
    }

    /// Reads now, or after whatever you're already listening to.
    private func speak(_ text: String, source: String) {
        if reader.isActive {
            waiting = (text, source)
        } else {
            readingAuto = reader.read(text, source: source, quiet: true)
            if readingAuto { reader.flash("Auto-reading — stop as usual, or pause auto-read from the menu") }
        }
    }
}
