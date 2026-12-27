import AppKit
import Carbon.HIToolbox
import CryptoKit
import EarshotCore

/// Posts what the phone sent as real mouse and key events. RustDesk's own way in waits
/// behind its picture; this one doesn't.
final class PhoneControl {
    static let shared = PhoneControl()
    /// Marks our events ("ERPH").
    static let mark: Int64 = 0x45525048

    private let queue = DispatchQueue(label: "earshot.phone-control", qos: .userInteractive)
    private let source: CGEventSource? = {
        // Private: a key held on the Mac's keyboard doesn't mix with the phone's.
        let s = CGEventSource(stateID: .privateState)
        s?.userData = PhoneControl.mark
        return s
    }()
    // Queue only.
    private var held = Set<PhoneInput.Button>()
    private var heldKeys = Set<CGKeyCode>()
    private var lastPoint = CGPoint.zero, lastPointAt = 0.0
    private var placed = true   // the last move had a display to go to
    private var clicks: Int64 = 0, lastClickAt = 0.0
    private var lastClick: (button: PhoneInput.Button, at: CGPoint)?
    private var second = 0.0, count = 0
    private var pinching = false, pinches = 0
    // Any thread, under the lock.
    private let lock = NSLock()
    private var generation = 0   // goes up when control ends: what is still queued is dropped
    private var backlog = 0      // key presses and events queued, not yet posted
    private static let maxBacklog = 4000

    private static let modifiers: [(PhoneInput.Modifier, CGEventFlags, Int)] = [
        (.ctrl, .maskControl, kVK_Control), (.alt, .maskAlternate, kVK_Option),
        (.shift, .maskShift, kVK_Shift), (.cmd, .maskCommand, kVK_Command),
    ]

    func post(_ input: PhoneInput) {
        let letsGo = switch input {
        case .button(_, down: false, _), .key(_, .up, _), .pinchEnded: true   // must always work, or a button stays down
        default: false
        }
        let cost = if case .text(let s) = input { PhoneInput.pieces(s).count } else { 1 }
        let mine: Int? = lock.withLock {
            guard letsGo || backlog == 0 || backlog + cost <= Self.maxBacklog else { return nil }
            backlog += cost
            return generation
        }
        guard let mine else { return }
        queue.async {
            defer { self.lock.withLock { self.backlog -= cost } }
            guard self.current(mine) else { return }
            // Safety valve: far more than fingers can do.
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.second >= 1 { self.second = now; self.count = 0 }
            self.count += 1
            if self.count > 400 {
                if self.count == 401 { Log.write("phone control: too many events; dropping the rest of this second") }
                if !letsGo { return }
            }
            self.now(input, mine)
        }
    }

    private func current(_ g: Int) -> Bool { lock.withLock { g == generation } }

    /// The phone is gone or no longer allowed: drop what it still had queued, at once, and
    /// let go of whatever it was holding.
    func releaseAll() {
        lock.withLock { generation += 1 }
        queue.async {
            for b in self.held { self.button(b, down: false, []) }
            for k in self.heldKeys { self.key(k, down: false, []) }
            self.held = []
            self.heldKeys = []
            self.endPinch()
        }
    }

    private func now(_ input: PhoneInput, _ mine: Int) {
        switch input {
        case let .move(x, y, ox, oy):
            // A display that just moved (its screen size changed): don't click on another one.
            guard let b = Self.display(at: CGPoint(x: ox, y: oy)) else { placed = false; return }
            placed = true
            move(to: CGPoint(x: b.minX + min(x * b.width, b.width - 1), y: b.minY + min(y * b.height, b.height - 1)))
        case let .moveBy(dx, dy):
            let p = pointer
            let to = CGPoint(x: p.x + dx, y: p.y + dy)
            let b = Self.displays().first { $0.contains(to) } ?? Self.displays().first { $0.contains(p) } ?? .zero
            move(to: CGPoint(x: min(max(to.x, b.minX), b.maxX - 1), y: min(max(to.y, b.minY), b.maxY - 1)))
        case let .button(b, down, mods):
            guard placed || !down else { return }
            button(b, down: down, mods)
        case let .scroll(dx, dy, pixels, mods):
            // Shift and a wheel scrolls sideways, as with a mouse.
            let sideways = !pixels && mods.contains(.shift)
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: pixels ? .pixel : .line, wheelCount: 2,
                                  wheel1: sideways ? 0 : dy, wheel2: sideways ? dy : dx, wheel3: 0) else { return }
            e.flags = Self.flags(mods.subtracting([.shift]))
            send(e)
        case let .key(code, phase, mods):
            let code = CGKeyCode(code)
            switch phase {
            case .down: heldKeys.insert(code); key(code, down: true, mods)
            case .up: heldKeys.remove(code); key(code, down: false, mods)
            case .press: press(code, mods)
            }
        case let .text(s):
            for piece in PhoneInput.pieces(s) {
                guard current(mine) else { return }
                switch piece {
                case "\n": press(CGKeyCode(kVK_Return), [])
                case "\t": press(CGKeyCode(kVK_Tab), [])
                default:
                    let units = Array(piece.utf16)
                    for down in [true, false] {
                        guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                        e.flags = []
                        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                        send(e)
                    }
                }
                usleep(3000)
            }
        case let .desktop(to):
            if to == .left || to == .right, jump(right: to == .right) { return }
            // macOS takes Ctrl+Arrow as a desktop switch only with the fn flag.
            let arrow = CGKeyCode([.left: kVK_LeftArrow, .right: kVK_RightArrow, .up: kVK_UpArrow, .down: kVK_DownArrow][to]!)
            press(arrow, [.ctrl])
        case let .pinch(by):
            guard placed else { return }
            if !pinching { pinching = true; pinch(0, .began) }
            pinch(by, .changed)
            // Its end can get lost with the connection.
            pinches += 1
            let this = pinches
            queue.asyncAfter(deadline: .now() + 1) { if this == self.pinches { self.endPinch() } }
        case .pinchEnded: endPinch()
        }
    }

    // MARK: Desktops

    private var jumpsFailed = 0, jumpFailedAt = 0.0   // in a row; queue only

    /// To the next desktop without the slide: each picture of a slide is a whole new screen
    /// to send, and the phone gets the desktop itself only after all of them. A trackpad
    /// swipe of almost no length but at great speed is over as it begins.
    /// False: not done, the usual way is still open.
    private func jump(right: Bool) -> Bool {
        // Later versions want these events in another form, and can hang on this one.
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion <= 26,
              // Not working just now: no half second lost on each switch for a while.
              jumpsFailed < 2 || CFAbsoluteTimeGetCurrent() - jumpFailedAt > 60,
              let from = Desktops.place, right ? from.at < from.count - 1 : from.at > 0 else { return false }
        guard let events = Self.swipe(right: right, source: source) else { return false }
        for e in events {
            e.setIntegerValueField(.eventSourceUserData, value: Self.mark)
            e.post(tap: .cgSessionEventTap)
        }
        // Until it's there, so that a tap right behind it lands on the new desktop.
        let began = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - began < 0.7 {
            usleep(5000)
            if let now = Desktops.place, now != from {
                jumpsFailed = 0
                Log.write("phone control: desktop \(from.at + 1) to \(now.at + 1) in \(Int((CFAbsoluteTimeGetCurrent() - began) * 1000)) ms")
                return true
            }
        }
        jumpsFailed += 1
        jumpFailedAt = CFAbsoluteTimeGetCurrent()
        Log.write("phone control: the quick desktop switch did nothing; using Ctrl+Arrow")
        return false
    }

    /// The Dock's swipe between desktops, which CGEvent has no public names for: 30 is the
    /// event, 110 its kind (23: a Dock swipe), 123 the way (1: sideways), 124 how far,
    /// 129 and 130 how fast, 132 the phase. With only a start and an end, Mission Control
    /// doesn't take it. (Found by the InstantSpaceSwitcher project, MIT.)
    static func swipe(right: Bool, source: CGEventSource?) -> [CGEvent]? {
        let way = right ? 1.0 : -1.0
        var all: [CGEvent] = []
        for phase in [Phase.began, .changed, .ended] {
            guard let e = CGEvent(source: source), let type = CGEventType(rawValue: 30) else { return nil }
            e.type = type
            e.flags = []
            for (field, value) in [(110, 23), (132, phase.rawValue), (123, 1)] as [(UInt32, Int64)] {
                guard let f = CGEventField(rawValue: field) else { return nil }
                e.setIntegerValueField(f, value: value)
            }
            for (field, value) in [(124, way * 0.000016), (129, way * 2000), (130, way * 2000)] as [(UInt32, Double)] {
                guard let f = CGEventField(rawValue: field) else { return nil }
                e.setDoubleValueField(f, value: value)
            }
            all.append(e)
        }
        return all
    }

    // MARK: Pinch

    private enum Phase: Int64 { case began = 1, changed = 2, ended = 4 }

    private func endPinch() {
        guard pinching else { return }
        pinching = false
        pinch(0, .ended)
    }

    /// What a trackpad sends for two fingers moving apart. CGEvent has no public names for it:
    /// 29 is a gesture, 110 its kind (8: zoom), 113 the amount and 132 the phase.
    private func pinch(_ by: Double, _ phase: Phase) {
        guard let e = CGEvent(source: source), let gesture = CGEventType(rawValue: 29),
              let kind = CGEventField(rawValue: 110), let amount = CGEventField(rawValue: 113),
              let state = CGEventField(rawValue: 132) else { return }
        e.type = gesture
        e.setIntegerValueField(kind, value: 8)
        e.setDoubleValueField(amount, value: by)
        e.setIntegerValueField(state, value: phase.rawValue)
        e.location = pointer
        e.flags = []
        send(e)
    }

    // MARK: Pointer

    /// Where the pointer is. Just after our own move macOS can still say the old place.
    private var pointer: CGPoint {
        CFAbsoluteTimeGetCurrent() - lastPointAt < 0.5 ? lastPoint : CGEvent(source: nil)?.location ?? lastPoint
    }

    private static func cg(_ b: PhoneInput.Button) -> (CGMouseButton, down: CGEventType, up: CGEventType, drag: CGEventType, number: Int64) {
        switch b {
        case .left: (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged, 0)
        case .right: (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged, 1)
        case .wheel: (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged, 2)
        case .back: (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged, 3)
        case .forward: (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged, 4)
        }
    }

    private func move(to p: CGPoint) {
        lastPoint = p
        lastPointAt = CFAbsoluteTimeGetCurrent()
        let b = PhoneInput.Button.allCases.first(where: held.contains)
        let kind = b.map(Self.cg)
        guard let e = CGEvent(mouseEventSource: source, mouseType: kind?.drag ?? .mouseMoved, mouseCursorPosition: p,
                              mouseButton: kind?.0 ?? .left) else { return }
        if let kind { e.setIntegerValueField(.mouseEventButtonNumber, value: kind.number) }
        e.flags = []
        send(e)
    }

    private func button(_ b: PhoneInput.Button, down: Bool, _ mods: Set<PhoneInput.Modifier>) {
        let p = pointer, now = CFAbsoluteTimeGetCurrent()
        if down {
            let again = lastClick.map { $0.button == b && hypot($0.at.x - p.x, $0.at.y - p.y) < 6 } ?? false
            clicks = again && now - lastClickAt <= NSEvent.doubleClickInterval ? clicks + 1 : 1
            lastClickAt = now
            lastClick = (b, p)
            held.insert(b)
        } else {
            held.remove(b)
        }
        let kind = Self.cg(b)
        guard let e = CGEvent(mouseEventSource: source, mouseType: down ? kind.down : kind.up, mouseCursorPosition: p,
                              mouseButton: kind.0) else { return }
        e.setIntegerValueField(.mouseEventButtonNumber, value: kind.number)
        e.setIntegerValueField(.mouseEventClickState, value: max(1, clicks))
        e.flags = Self.flags(mods)
        send(e)
    }

    private static func displays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).map(CGDisplayBounds)
    }

    private static func display(at origin: CGPoint) -> CGRect? {
        let all = displays()
        return all.count == 1 ? all[0] : all.first { abs($0.minX - origin.x) < 1 && abs($0.minY - origin.y) < 1 }
    }

    // MARK: Keys

    private static func flags(_ mods: Set<PhoneInput.Modifier>) -> CGEventFlags {
        modifiers.reduce(into: []) { if mods.contains($1.0) { $0.insert($1.1) } }
    }

    private static let arrows: Set<Int> = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]

    private func key(_ code: CGKeyCode, down: Bool, _ mods: Set<PhoneInput.Modifier>) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        var f = Self.flags(mods)
        // As a real keyboard sends them.
        if Self.arrows.contains(Int(code)) { f.formUnion([.maskSecondaryFn, .maskNumericPad]) }
        e.flags = f
        send(e)
    }

    /// Presses the modifiers too, as fingers would: the ⌘Tab switcher closes only when ⌘ is let go.
    private func press(_ code: CGKeyCode, _ mods: Set<PhoneInput.Modifier>) {
        let used = Self.modifiers.filter { mods.contains($0.0) }
        var on: CGEventFlags = []
        func modifier(_ m: (PhoneInput.Modifier, CGEventFlags, Int), _ down: Bool) {
            if down { on.insert(m.1) } else { on.remove(m.1) }
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(m.2), keyDown: down) else { return }
            e.flags = on
            send(e)
        }
        used.forEach { modifier($0, true) }
        if !used.isEmpty { usleep(4000) }
        key(code, down: true, mods)
        usleep(4000)
        key(code, down: false, mods)
        used.reversed().forEach { modifier($0, false) }
    }

    private func send(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: Self.mark)
        e.post(tap: .cghidEventTap)
    }
}

/// The secret a phone proves it holds before it may control the Mac over Earshot's link.
/// Being the phone on Tailscale isn't enough: any app on the phone could open the link.
enum PhoneKeys {
    private static var file: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Earshot/phone-keys.json")
    }

    private static func load() -> [String: Data] {
        guard let file, let d = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: Data].self, from: d)) ?? [:]
    }

    static var any: Bool { !load().isEmpty }

    static func allow(_ key: Data, ip: String) -> Bool {
        guard let file else { return false }
        var all = load()
        all[ip] = key
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Empty and private first, so the key is never readable by others.
            if !FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return false }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let h = try FileHandle(forWritingTo: file)
            defer { try? h.close() }
            try h.truncate(atOffset: 0)
            try h.write(contentsOf: JSONEncoder().encode(all))
            return true
        } catch {
            Log.write("phone control: can't save the phone's key (\(error))")
            return false
        }
    }

    static func forgetAll() {
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    static func proves(_ proof: Data, nonce: Data, ip: String) -> Bool {
        guard let key = load()[ip], key.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data("earshot-control-1".utf8) + nonce,
                                                      using: SymmetricKey(data: key))
    }

    static func nonce() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
}

/// Fast mode, while the phone is connected: a smaller picture to send, and desktops that
/// fade instead of slide. Both go back when the phone leaves or Earshot quits. Main thread.
enum FastMode {
    private static let fadeKey = "fastModeTurnedFadeOn"
    private static var saved: (display: CGDirectDisplayID, mode: CGDisplayMode, fast: CGDisplayMode)?
    enum Size: String { case medium, small }
    private(set) static var size: Size?
    static var on: Bool { size != nil }

    static func set(_ want: Size?) {
        guard want != size else { return }
        let wasOn = on
        size = want
        if let want {
            shrink(to: want)
            if !wasOn, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                UserDefaults.standard.set(true, forKey: fadeKey)
                setFade(true)
            }
        } else {
            if let s = saved {
                saved = nil
                // Only if nobody picked another size meanwhile.
                if CGDisplayCopyDisplayMode(s.display)?.ioDisplayModeID == s.fast.ioDisplayModeID { apply(s.mode, to: s.display) }
            }
            restoreFade()
        }
        Log.write("fast mode: \(want?.rawValue ?? "off")")
    }

    /// At launch: a crash can leave the fade on (the screen size goes back by itself).
    static func restoreFade() {
        guard UserDefaults.standard.bool(forKey: fadeKey) else { return }
        UserDefaults.standard.removeObject(forKey: fadeKey)
        setFade(false)
    }

    private static func shrink(to size: Size) {
        let d = CGMainDisplayID()
        guard var now = CGDisplayCopyDisplayMode(d),
              let all = CGDisplayCopyAllDisplayModes(d, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] else { return }
        // Already shrunk by us: choose from the size before, which is also the one to go back to.
        if let s = saved, s.display == d, s.fast.ioDisplayModeID == now.ioDisplayModeID { now = s.mode }
        let usable = all.filter { $0.isUsableForDesktopGUI() }
        func plain(_ m: CGDisplayMode) -> ScreenMode {
            ScreenMode(width: m.width, height: m.height, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight, refresh: m.refreshRate)
        }
        guard let i = ScreenMode.fast(from: usable.map(plain), now: plain(now), half: size == .medium) else {
            Log.write("fast mode: no smaller screen size of this shape"); return
        }
        if apply(usable[i], to: d) { saved = (d, now, usable[i]) }
    }

    @discardableResult
    private static func apply(_ mode: CGDisplayMode, to d: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        CGConfigureDisplayWithDisplayMode(config, d, mode, nil)
        // For as long as Earshot runs: macOS puts the size back even after a crash.
        let r = CGCompleteDisplayConfiguration(config, .forAppOnly)
        Log.write("fast mode: screen \(mode.pixelWidth)x\(mode.pixelHeight) \(r == .success ? "set" : "refused (\(r.rawValue))")")
        return r == .success
    }

    /// "Reduce motion". macOS has no public way to set it; without this one the slide just stays.
    private static func setFade(_ v: Bool) {
        typealias Set = @convention(c) (Bool) -> Void
        guard let lib = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_NOW),
              let f = dlsym(lib, "_AXInterfaceSetReduceMotionEnabled") else { return }
        unsafeBitCast(f, to: Set.self)(v)
    }
}
