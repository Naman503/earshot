import AppKit
import ApplicationServices
import EarshotCore

/// The Claude chat open on screen, for a voice conversation: finds out exactly which one
/// it is, puts the user's words into its message box and presses Send. It touches only
/// that box and that button, never the keyboard or the pointer, and gives up at any doubt.
enum ChatBox {
    struct Chat: Sendable {
        let id: String, title: String, mode: String, transcript: URL
        /// What Claude said last in it.
        var last = ""
        /// It stopped before the end of its answer.
        var isStopped = false
        /// What's attached in its box already, and would go along.
        var attached: [String] = []
    }
    /// Why it wasn't sent, as it's said aloud.
    struct Problem: Error {
        let words: String
        /// The words are in the chat's box; only Send wasn't pressed.
        var isWritten = false
        init(_ words: String, isWritten: Bool = false) { self.words = words; self.isWritten = isWritten }
    }

    /// Lets go of a message until the very moment Send is pressed.
    final class Ticket: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false, pressed = false, held = false
        /// False when it's too late.
        func cancel() -> Bool { lock.withLock { if !pressed { cancelled = true }; return cancelled } }
        var isCancelled: Bool { lock.withLock { cancelled } }
        /// The user is making a sound that may turn out to be “no”: not now.
        func hold(_ on: Bool) { lock.withLock { held = on } }
        /// Waits for that to be over; a sound that goes on and on is a no.
        fileprivate func waitForQuiet() {
            for _ in 0..<300 where lock.withLock({ held && !cancelled }) { usleep(50_000) }
        }
        /// The last word on it: true once, and no cancelling after that.
        fileprivate func press() -> Bool { lock.withLock { if !cancelled, !held { pressed = true }; return pressed } }
    }

    /// Where to look (tests look elsewhere).
    struct Place: Sendable {
        var bundle = "com.anthropic.claudefordesktop", host: String? = "claude.ai"
        var records = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        var transcripts = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        /// Brings a chat up in the app, with its id after it. nil: it can't be.
        var link: String? = "claude://code/continue?session="
    }
    nonisolated(unsafe) static var place = Place()

    // MARK: Which chat

    /// The one chat on screen, or the one with this id, if it can take a message right now.
    static func open(_ id: String? = nil) throws -> Chat {
        guard let id else { return try look().chat }
        let wanted = try record(id)
        guard lastReply(wanted.transcript) != nil else { throw Problem("That session is still working, or waiting for something on its screen.") }
        if let now = try? look().chat, now.id == id { return now }
        // (An id is letters, digits, "_" and "-" only: it was checked against its record.)
        if let link = place.link, let url = URL(string: link + id) { NSWorkspace.shared.open(url) }
        var last: Error = Problem("I couldn't bring that session up in Claude.")
        var there = 0
        for _ in 0..<16 {
            usleep(500_000)
            do {
                let chat = try look().chat
                if chat.id == id { return chat }
            } catch let wrong {
                last = wrong
                // It's there, and that won't change by itself.
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: place.bundle).first,
                   chatPages(AXUIElementCreateApplication(app.processIdentifier)).contains(where: { $0.1 == id }) { there += 1 }
                if there >= 4 { throw last }
            }
        }
        throw last
    }

    /// The id of the chat the user has in front, as far as that's clear.
    static func front() -> String? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: place.bundle).first else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 2)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let pages = chatPages(root), front = pages.filter(\.2)
        return front.count == 1 ? front[0].1 : pages.count == 1 ? pages[0].1 : nil
    }

    private struct Seen { let chat: Chat, page: AXUIElement, box: AXUIElement }

    private static func look() throws -> Seen {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: place.bundle).first else { throw Problem("Claude isn't open.") }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 2)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var pages: [(page: AXUIElement, id: String, front: Bool)] = []
        // The page's contents show up a moment after they're first asked for.
        for _ in 0..<8 {
            pages = chatPages(root)
            if let first = pages.first, try !boxes(in: first.page).isEmpty { break }
            usleep(250_000)
        }
        let old = try pages.flatMap { try boxes(in: $0.page) }
        if !old.isEmpty {
            old.forEach(refresh)
            usleep(200_000)
            pages = chatPages(root)
        }
        let front = pages.filter(\.front)
        guard let page = front.count == 1 ? front[0] : pages.count == 1 ? pages[0] : nil else {
            throw Problem(pages.isEmpty ? "No chat is open in Claude." : "More than one chat window is open, so I can't tell which one you mean.")
        }
        let found = try boxes(in: page.page)
        guard found.count == 1, let box = found.first else {
            throw Problem(found.isEmpty ? "I can't find that chat's message box." : "Two chats are open side by side, so I can't tell which one you mean.")
        }
        var chat = try record(page.id)
        guard draft(in: box).isEmpty else { throw Problem("There's already something written in that chat's box, so I left it alone.") }
        chat.attached = try attachments(page.page, box)
        if !chat.attached.isEmpty { Log.write("talk chat: attached: \(Log.quote(chat.attached.joined(separator: ", "), 120))") }
        guard let last = lastReply(chat.transcript) else {
            throw Problem("That chat is still working, or waiting for you. Ask me again when it's done.")
        }
        chat.last = last.text
        chat.isStopped = last.isStopped
        return Seen(chat: chat, page: page.page, box: box)
    }

    /// A window that's hidden behind others keeps showing what was there when it was last seen.
    /// Asking its box to be in view (it always is) brings it up to date a moment later.
    private static func refresh(_ box: AXUIElement) { AXUIElementPerformAction(box, "AXScrollToVisible" as CFString) }

    /// Claude's last answer, or nil when that chat isn't done.
    private static func lastReply(_ transcript: URL) -> (text: String, isStopped: Bool)? {
        SessionTranscript.open(tail: tail(transcript, 400_000), partial: true)
    }

    private static func chatPages(_ root: AXUIElement) -> [(AXUIElement, String, Bool)] {
        let focused = root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        var windows = root.elements(kAXWindowsAttribute)
        // (Windows on another desktop aren't in the list.)
        if windows.isEmpty, let focused { windows = [focused] }
        return windows.compactMap { w in
            var id: String?
            let page = w.first(limit: 1500) { el in
                guard el.role == "AXWebArea" else { return false }
                id = chatID(el)
                return id != nil
            }
            return page.flatMap { p in id.map { (p, $0, focused.map { CFEqual($0, w) } ?? false) } }
        }
    }

    private static func chatID(_ page: AXUIElement) -> String? {
        guard let url = page.value("AXURL") as? URL, place.host == nil || url.host == place.host else { return nil }
        return TalkChat.id(inPath: url.path)
    }

    private static func boxes(in page: AXUIElement) throws -> [AXUIElement] {
        try page.all { $0.role == "AXTextArea" && $0.label == "Prompt" }
    }

    /// What Claude itself keeps about the chat: its name, how freely it may act, its transcript.
    private static func record(_ id: String) throws -> Chat {
        guard TalkChat.id(inPath: id) == id else { throw Problem("I can't tell which chat that is.") }
        let fm = FileManager.default
        func inside(_ u: URL) -> [URL] { (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [] }
        let files = inside(place.records).flatMap(inside).map { $0.appendingPathComponent("\(id).json") }.filter { fm.fileExists(atPath: $0.path) }
        // One for each account Claude was used with. They must all mean the same transcript; the newest has the current name.
        let newest = files.sorted { changed($0) > changed($1) }
        let records = newest.compactMap { f in (try? Data(contentsOf: f)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        guard let o = records.first, records.count == files.count, records.allSatisfy({ $0["sessionId"] as? String == id }),
              Set(records.map { $0["cliSessionId"] as? String }).count == 1, let cli = o["cliSessionId"] as? String, UUID(uuidString: cli) != nil,
              let transcript = inside(place.transcripts).map({ $0.appendingPathComponent("\(cli).jsonl") }).first(where: { fm.fileExists(atPath: $0.path) })
        else { throw Problem("I can't tell which chat that is.") }
        // (The newest is the account in use; the others are from when they last were. With an unknown mode it always asks first.)
        // (So it does if any of them acts without asking.)
        let modes = records.map { $0["permissionMode"] as? String ?? "" }
        let mode = modes.allSatisfy(TalkChat.asksFirst.contains) ? modes[0] : ""
        return Chat(id: id, title: o["title"] as? String ?? "", mode: mode, transcript: transcript)
    }

    private static func changed(_ file: URL) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date) ?? .distantPast
    }

    private static func draft(in box: AXUIElement) -> String {
        TalkChat.plain((box.value(kAXValueAttribute) as? String) ?? "?")
    }

    /// The box isn't built the way it used to be.
    static let unknown = "?"

    /// What can be taken out of the box again. Only inside its own frame, the one with the Send button:
    /// what stands above that (waiting messages, suggestions) has such buttons, too.
    private static func attachments(_ page: AXUIElement, _ box: AXUIElement) throws -> [String] {
        func isBar(_ e: AXUIElement) throws -> Bool { try !e.all { ($0.role == "AXButton" && TalkChat.isSend($0.label)) || ($0.role == "AXPopUpButton" && $0.label == "Add") }.isEmpty }
        var e = box
        for _ in 0..<8 {
            guard let up = e.element(kAXParentAttribute), up.role != "AXWebArea" else { return [unknown] }
            e = up
            guard try isBar(e) else { continue }
            // (Files have a row of their own around that.)
            for _ in 0..<2 { if let up = e.element(kAXParentAttribute), up.role != "AXWebArea", (up.frame?.height ?? 999) < (box.frame?.height ?? 0) + 160 { e = up } }
            let inside = try e.all { $0.role == "AXButton" && $0.label.hasPrefix("Remove") }
            guard inside.isEmpty else { return inside.map(\.label) }
            // Just above it, it may belong to the box or not. (Waiting messages don't.)
            guard let f = box.frame else { return [unknown] }
            let near = CGRect(x: f.minX - 40, y: f.minY - 180, width: f.width + 80, height: f.height + 220)
            let other = try page.all { $0.role == "AXButton" && $0.label.hasPrefix("Remove") && $0.label != "Remove from queue" && ($0.frame.map(near.intersects) ?? false) }
            if !other.isEmpty { Log.write("talk chat: near the box: \(Log.quote(other.map(\.label).joined(separator: ", "), 120))") }
            return other.isEmpty ? [] : [unknown]
        }
        return [unknown]
    }

    // MARK: Sending

    /// Puts `text` into the box of `chat` and presses Send. Returns where the transcript ended before.
    static func send(_ text: String, to chat: Chat, _ ticket: Ticket) throws -> UInt64 {
        // All of it again: time has passed.
        let now = try look()
        guard now.chat.id == chat.id, now.chat.transcript == chat.transcript else { throw Problem("Another chat is open now, so I didn't send it.") }
        guard now.chat.mode == chat.mode, now.chat.last == chat.last, now.chat.attached == chat.attached else { throw Problem("That chat changed in the meantime, so I didn't send it.") }
        let end = size(chat.transcript)
        guard !ticket.isCancelled else { throw Problem("Not sent.") }
        // Looking took a moment, too: these two right before writing.
        guard draft(in: now.box).isEmpty, chatID(now.page) == chat.id else { throw Problem("That chat changed in the meantime, so I didn't send it.") }
        do {
            guard AXUIElementSetAttributeValue(now.box, kAXValueAttribute as CFString, text as CFString) == .success else { throw Problem("I couldn't write in that chat's box.") }
            var button: AXUIElement?
            for _ in 0..<30 where button == nil {
                refresh(now.box)
                usleep(100_000)
                guard !ticket.isCancelled else { throw Problem("Not sent.") }
                if draft(in: now.box) == TalkChat.plain(text) { button = try sendButton(now.page, now.box) }
            }
            if button == nil, draft(in: now.box) == TalkChat.plain(text), !ticket.isCancelled {
                throw Problem("Your words are in that chat's box, but I can't find its Send button. Press Return there to send them.", isWritten: true)
            }
            guard let button else { throw Problem("I couldn't get your words into that chat properly, so I didn't send them.") }
            ticket.waitForQuiet()
            guard lastReply(chat.transcript)?.text == chat.last, draft(in: now.box) == TalkChat.plain(text), chatID(now.page) == chat.id else {
                throw Problem("That chat changed in the meantime, so I didn't send it.")
            }
            guard ticket.press() else { throw Problem("Not sent.") }
            let pressed = AXUIElementPerformAction(button, kAXPressAction as CFString)
            // (No answer in time doesn't mean it wasn't pressed: the transcript will tell.)
            guard pressed == .success || pressed == .cannotComplete else { throw Problem("Your words are in that chat's box, but its Send button didn't work. Press Return there to send them.", isWritten: true) }
        } catch {
            if (error as? Problem)?.isWritten != true { takeBack(text, from: now.box) }
            throw error
        }
        return end
    }

    /// Empties the box again, if it holds these words and nothing else.
    private static func takeBack(_ text: String, from box: AXUIElement) {
        // (They may still be on their way in.)
        for _ in 0..<15 {
            refresh(box)
            usleep(100_000)
            if draft(in: box) == TalkChat.plain(text) {
                AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, "" as CFString)
                return
            }
        }
    }

    private static func sendButton(_ page: AXUIElement, _ box: AXUIElement) throws -> AXUIElement? {
        guard let f = box.frame else { return nil }
        let near = CGRect(x: f.minX - 40, y: f.minY - 60, width: f.width + 160, height: f.height + 140)
        let buttons = try page.all { $0.role == "AXButton" && ($0.frame.map(near.intersects) ?? false) }
        let send = buttons.filter { TalkChat.isSend($0.label) && $0.value(kAXEnabledAttribute) as? Bool != false }
        if send.count != 1 { Log.write("talk chat: \(send.count) Send buttons among \(Log.quote(buttons.map(\.label).joined(separator: ", "), 200))") }
        return send.count == 1 ? send[0] : nil
    }

    // MARK: The transcript

    static func added(to transcript: URL, since end: UInt64) -> Data {
        guard let h = try? FileHandle(forReadingFrom: transcript) else { return Data() }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: end)) != nil, let data = try? h.readToEnd() else { return Data() }
        return data
    }

    private static func size(_ file: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func tail(_ file: URL, _ bytes: UInt64) -> String {
        let all = size(file)
        // (The first line is taken for a cut one: give it one to lose.)
        let text = String(decoding: added(to: file, since: all > bytes ? all - bytes : 0), as: UTF8.self)
        return all > bytes ? text : "{}\n" + text
    }
}

private extension AXUIElement {
    func value(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &v) == .success ? v : nil
    }
    func element(_ name: String) -> AXUIElement? {
        value(name).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    func elements(_ name: String) -> [AXUIElement] { value(name) as? [AXUIElement] ?? [] }
    var role: String { value(kAXRoleAttribute) as? String ?? "" }
    var label: String {
        [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { value($0) as? String }.first { !$0.isEmpty } ?? ""
    }
    var frame: CGRect? {
        guard let v = value("AXFrame"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &r) ? r : nil
    }

    /// Breadth first; `nil` when it isn't among the first `limit`.
    func first(limit: Int, _ want: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [self], i = 0
        while i < queue.count, i < limit {
            if want(queue[i]) { return queue[i] }
            queue += queue[i].elements(kAXChildrenAttribute)
            i += 1
        }
        return nil
    }

    /// Everything on this page, but not on pages inside it (Claude's browser pane).
    /// A page too large to see all of could hide a second chat: that's a doubt, too.
    func all(_ want: (AXUIElement) -> Bool) throws -> [AXUIElement] {
        var out: [AXUIElement] = [], stack = elements(kAXChildrenAttribute), n = 0
        while let el = stack.popLast() {
            n += 1
            guard n < 30_000 else { throw ChatBox.Problem("That chat is too long for me to check safely, so I left it alone.") }
            if want(el) { out.append(el) }
            if el.role != "AXWebArea" { stack += el.elements(kAXChildrenAttribute) }
        }
        return out
    }
}
