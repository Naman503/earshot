import AppKit
import AVFoundation
import EarshotCore
import Foundation
import Network

/// Where Earshot's voice is heard while the phone is connected.
enum AudioFrom: String, CaseIterable {
    /// On the phone only: the Mac (and earbuds on the Mac) stay silent.
    case phone
    /// On the Mac, as without the phone.
    case mac
}

/// Sends Earshot's own voice, and where each word is on screen, straight to the
/// RustDesk Phone app over Tailscale. The phone keeps a small head start and plays it
/// without RustDesk's gaps, and draws the highlight in step with what it plays.
///
/// Who may connect: a Tailscale address that is connected *into* RustDesk's direct-access
/// port while RustDesk's session window (`--cm`, shown only for a logged-in session) is up,
/// and that Tailscale identifies as a phone on this Mac's own account (so other devices,
/// servers and shared-in nodes are refused). Checked on connect and every 5 s after. The listener is bound to the Mac's Tailscale
/// address only.
final class PhoneLink {
    static let shared = PhoneLink()

    /// Main thread: connection or mode changed.
    var onChange: (() -> Void)?
    /// Main thread: the phone asked for another mode.
    var onSetMode: ((AudioFrom) -> Void)?

    private final class Client {
        let connection: NWConnection
        let ip: String
        var pending = 0          // bytes handed to the network, not yet sent
        var skipping = false
        let nonce = PhoneKeys.nonce()
        /// Proved it holds the key: may move, click and type, and use the camera and microphone.
        var control = false
        var room = Set<RoomCapture.Part>()   // what it has switched on
        var roomRequest = 0                  // the last one's number, echoed in the answers
        var pictureOnTheWay = false
        /// It wants the laptop's own screen dark.
        var dark = false
        var heardAt = ProcessInfo.processInfo.systemUptime
        init(_ c: NWConnection, ip: String) { connection = c; self.ip = ip }
    }

    /// Network and audio sending (never blocks).
    private let queue = DispatchQueue(label: "earshot.phone-link", qos: .userInitiated)
    /// Who-may-connect checks (runs lsof).
    private let checkQueue = DispatchQueue(label: "earshot.phone-link.check", qos: .utility)
    private var listener: NWListener?
    private var boundTo: String?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var position: Int64 = 0        // samples sent since the link opened (queue only)
    private var refusedLogged = Set<String>()
    private var timers: [DispatchSourceTimer] = []
    /// Its own: the window server can be slow to answer, and audio mustn't wait for it.
    private let desktopQueue = DispatchQueue(label: "earshot.phone-link.desktop", qos: .userInitiated)
    private var desktop: DesktopPlace?      // queue only: what the phones were last told
    private var roomStates: [RoomCapture.Part: RoomCapture.State] = [:]   // queue only
    private var heard: Int64 = 0            // queue only: microphone samples sent
    /// Queue only. Goes up with every stop from the menu; starts anew with every launch.
    private var roomStops = Int(Date().timeIntervalSince1970)

    private let lock = NSLock()
    private var connectedCount = 0         // under lock
    private var sentPosition: Int64 = 0    // under lock: samples rendered so far
    private var lastTapAt = 0.0            // under lock: when the last block arrived
    private var mode: AudioFrom = .phone   // under lock
    private var screenSize = CGSize.zero   // under lock: the main display, in points
    private var roomInUse = false          // under lock

    /// More than this waiting for one phone (2 s of audio): skip audio until it catches up.
    private let skipAbove = 2 * 2 * PhoneLinkWire.rate
    /// More than this (10 s): the phone stopped reading; drop it.
    private let dropAbove = 10 * 2 * PhoneLinkWire.rate

    private weak var tapNode: AVAudioNode?

    /// The phone is connected right now.
    var connected: Bool { lock.withLock { connectedCount > 0 } }
    /// Earshot should be heard on the phone only (connected and mode is phone).
    var phoneOnly: Bool { lock.withLock { connectedCount > 0 && mode == .phone } }

    // MARK: Start

    func start(mode: AudioFrom) {
        let size = { NSScreen.screens.first?.frame.size ?? .zero }
        lock.withLock { self.mode = mode; self.screenSize = size() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let s = size()
            self.lock.withLock { self.screenSize = s }
            self.queue.async { self.broadcast(PhoneLinkWire.json("Z", ["screenW": s.width, "screenH": s.height])) }
        }
        FastMode.restoreFade()
        DarkScreen.restore()
        DarkScreen.onExposed = { on in
            self.queue.async {
                for c in self.clients.values where c.control && c.dark { self.send(PhoneLinkWire.json("B", ["exposed": on]), to: c) }
            }
        }
        startRoom()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.desktopQueue.async { self?.checkDesktop() }
        }
        every(1, on: desktopQueue) { self.checkDesktop() }    // added, closed or moved ones: nothing tells us
        queue.async { self.bindIfNeeded() }
        every(30, on: queue) { self.bindIfNeeded() }          // Tailscale up later, or a new address
        every(2, on: queue) {
            // The phone pings every 3 s. A frozen app or a dead battery doesn't, while the
            // connection can look alive for minutes: nothing may stay on for that.
            for c in self.clients.values where ProcessInfo.processInfo.systemUptime - c.heardAt > 12 {
                Log.write("phone link: nothing from \(c.ip) for 12 s; closing its link")
                self.close(c)
            }
            self.broadcast(PhoneLinkWire.frame("P", Data()))  // keeps quiet links open
        }
        every(5, on: checkQueue) { self.recheckClients() }
    }

    /// Desktop queue only.
    private func checkDesktop() {
        guard connected else { return }
        let now = Desktops.place
        queue.async {
            guard now != self.desktop else { return }
            self.desktop = now
            self.broadcast(self.desktopFrame)
        }
    }

    /// What Earshot is doing, for the phone's one reading button.
    func setReading(_ state: String) {
        queue.async {
            guard self.reading != state else { return }
            self.reading = state
            self.broadcast(self.readingFrame)
        }
    }

    private var reading = "idle"   // queue only
    private var readingFrame: Data { PhoneLinkWire.json("E", ["state": reading]) }

    /// Queue only.
    private var desktopFrame: Data {
        PhoneLinkWire.json("D", ["at": desktop?.at ?? 0, "count": desktop?.count ?? 0])
    }

    private func every(_ seconds: Double, on q: DispatchQueue, _ work: @escaping () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + seconds, repeating: seconds)
        t.setEventHandler(handler: work)
        t.resume()
        timers.append(t)
    }

    func setMode(_ mode: AudioFrom) {
        let changed = lock.withLock { () -> Bool in
            defer { self.mode = mode }
            return self.mode != mode
        }
        guard changed else { return }
        queue.async { self.broadcast(PhoneLinkWire.json("M", ["audioFrom": mode.rawValue])) }
        DispatchQueue.main.async { self.onChange?() }
    }

    private func bindIfNeeded() {
        let ip = Self.tailscaleAddress()
        guard ip != boundTo || listener == nil else { return }
        listener?.cancel()
        listener = nil
        boundTo = ip
        guard let ip, let host = IPv4Address(ip), let port = NWEndpoint.Port(rawValue: PhoneLinkWire.port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 4
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: port)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.screen(c) }
            l.stateUpdateHandler = { [weak self, weak l] state in
                switch state {
                case .ready: Log.write("phone link: listening on \(ip):\(PhoneLinkWire.port) (Tailscale only)")
                case .failed(let e):
                    Log.write("phone link: listener failed (\(e)); retrying in 30 s")
                    l?.cancel()
                    if self?.listener === l { self?.listener = nil }
                case .cancelled:
                    if self?.listener === l { self?.listener = nil }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            Log.write("phone link: can't listen on \(ip) (\(error))")
        }
    }

    // MARK: Who may connect

    /// Tailscale addresses connected into RustDesk's direct-access port during a
    /// logged-in RustDesk session, that Tailscale says are a phone (Android/iOS) on this
    /// Mac's own Tailscale account and not a tagged device. Slow (runs lsof and
    /// tailscale): checkQueue only.
    private static func allowedPeers() -> Set<String> {
        guard PhoneMode.remoteSessionActive else { return [] }
        return PhoneLinkWire.rustDeskPeers(lsofOutput: lsofRustDesk()).filter(isOwnPhone)
    }

    private static var ownLogin: String?
    private static var phoneVerdicts: [String: (ok: Bool, at: Date)] = [:]

    /// Asks Tailscale who `ip` is (cached for a minute).
    private static func isOwnPhone(_ ip: String) -> Bool {
        if let v = phoneVerdicts[ip], Date().timeIntervalSince(v.at) < 60 { return v.ok }
        if ownLogin == nil,
           let status = tailscaleJSON(["status", "--json"]),
           let selfNode = status["Self"] as? [String: Any], let uid = selfNode["UserID"] as? NSNumber,
           let users = status["User"] as? [String: Any], let me = users[uid.stringValue] as? [String: Any] {
            ownLogin = me["LoginName"] as? String
        }
        var ok = false
        var why = "Tailscale couldn't say who it is"
        if let who = tailscaleJSON(["whois", "--json", ip]),
           let node = who["Node"] as? [String: Any],
           let login = (who["UserProfile"] as? [String: Any])?["LoginName"] as? String {
            let os = ((node["Hostinfo"] as? [String: Any])?["OS"] as? String ?? "").lowercased()
            let tagged = !((node["Tags"] as? [Any]) ?? []).isEmpty
            ok = login == ownLogin && !tagged && (os == "android" || os == "ios")
            why = "\(os) device of \(login)\(tagged ? ", tagged" : "")"
        }
        if !ok { Log.write("phone link: \(ip) isn't your phone on Tailscale (\(why))") }
        phoneVerdicts[ip] = (ok, Date())
        return ok
    }

    private static func tailscaleJSON(_ args: [String]) -> [String: Any]? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func ipOf(_ c: NWConnection) -> String? {
        guard case let .hostPort(host, _) = c.endpoint else { return nil }
        var ip = "\(host)"
        if let pct = ip.firstIndex(of: "%") { ip = String(ip[..<pct]) }
        return ip
    }

    /// Checks a new connection off the audio queue, then takes it on if allowed.
    private func screen(_ c: NWConnection) {
        guard let ip = Self.ipOf(c) else { c.cancel(); return }
        checkQueue.async {
            let peers = Self.allowedPeers()
            self.queue.async {
                guard peers.contains(ip) else {
                    if self.refusedLogged.insert(ip).inserted {
                        Log.write("phone link: refused \(ip) (not the phone of an open RustDesk session)")
                    }
                    c.cancel()
                    return
                }
                self.accept(c, ip: ip)
            }
        }
    }

    /// Every 5 s: a phone whose RustDesk session ended is dropped.
    private func recheckClients() {
        let ips = queue.sync { Set(clients.values.map(\.ip)) }
        guard !ips.isEmpty else { return }
        let peers = Self.allowedPeers()
        let gone = ips.subtracting(peers)
        guard !gone.isEmpty else { return }
        queue.async {
            for c in self.clients.values where gone.contains(c.ip) {
                Log.write("phone link: \(c.ip) left RustDesk; closing its link")
                self.close(c)
            }
        }
    }

    // MARK: Connections

    private func accept(_ c: NWConnection, ip: String) {
        let id = ObjectIdentifier(c)
        let client = Client(c, ip: ip)
        var parser = PhoneLinkWire.Parser()
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.clients[id] = client
                self.countChanged()
                let (screen, mode) = self.lock.withLock { (self.screenSize, self.mode) }
                self.send(PhoneLinkWire.json("H", ["v": 1, "rate": PhoneLinkWire.rate, "channels": 1,
                                                    "screenW": screen.width, "screenH": screen.height,
                                                    "audioFrom": mode.rawValue,
                                                    "nonce": client.nonce.base64EncodedString()]), to: client)
                self.send(self.readingFrame, to: client)
                self.desktop = nil   // may be old: nobody was connected
                self.desktopQueue.async { self.checkDesktop() }
                Log.write("phone link: \(ip) connected")
            case .failed, .cancelled:
                if self.clients.removeValue(forKey: id) != nil {
                    Log.write("phone link: \(ip) disconnected")
                    self.endControl(client)
                    self.countChanged()
                    // Back within seconds is a hiccup: don't flick the screen size.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { if !self.connected { FastMode.set(nil) } }
                }
            default: break
            }
        }
        func receive() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    client.heardAt = ProcessInfo.processInfo.systemUptime
                    do {
                        for f in try parser.feed(data) { self.handle(f.type, f.payload, from: client) }
                    } catch {
                        Log.write("phone link: bad data from \(ip); closing")
                        c.cancel(); return
                    }
                }
                if done || error != nil { c.cancel(); return }
                receive()
            }
        }
        receive()
        c.start(queue: queue)
    }

    /// Queue only.
    private func handle(_ type: Character, _ payload: Data, from client: Client) {
        if type == "I" {
            guard client.control, let input = PhoneInput(json: payload) else { return }
            PhoneControl.shared.post(input)
            return
        }
        if type == "Y" {
            client.pictureOnTheWay = false
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
        func data(_ k: String) -> Data? { (obj[k] as? String).flatMap { Data(base64Encoded: $0) } }
        switch type {
        case "S":
            guard let raw = obj["audioFrom"] as? String, let mode = AudioFrom(rawValue: raw) else { return }
            DispatchQueue.main.async { self.onSetMode?(mode) }
        case "C":
            if PhoneKeys.proves(data("proof") ?? Data(), nonce: client.nonce, ip: client.ip), AXIsProcessTrusted() {
                client.control = true
                // The phone keeps one link: an older one is dead.
                for c in clients.values where c !== client && c.ip == client.ip && c.control { self.close(c) }
            } else {
                endControl(client)
            }
            Log.write("phone control: \(client.control ? "on" : "not allowed yet") for \(client.ip)")
            tellControl(client)
        case "K":
            guard let key = data("key"), key.count == 32 else { return }
            askToAllow(key, client)
        case "Q":
            guard client.control, let on = obj["fast"] as? Bool else { return }
            let size = FastMode.Size(rawValue: obj["size"] as? String ?? "") ?? .small
            DispatchQueue.main.async {
                guard self.connected else { return }
                FastMode.set(on ? size : nil)
                self.queue.async { self.tellControl(client) }
            }
        case "B":
            guard client.control, let dark = obj["dark"] as? Bool else { return }
            client.dark = dark
            let any = clients.values.contains { $0.control && $0.dark }
            DispatchQueue.main.async {
                DarkScreen.set(any)
                let exposed = DarkScreen.exposed
                self.queue.async { self.send(PhoneLinkWire.json("B", ["exposed": exposed]), to: client) }
            }
        case "R":
            guard client.control, let camera = obj["camera"] as? Bool, let mic = obj["mic"] as? Bool else { return }
            client.roomRequest = obj["n"] as? Int ?? 0
            var room = Set<RoomCapture.Part>()
            // Sent before the phone knew it was turned off here: that stands.
            if obj["stops"] as? Int == roomStops {
                if camera { room.insert(.camera) }
                if mic { room.insert(.mic) }
            }
            if !client.room.contains(.camera) { client.pictureOnTheWay = false }
            client.room = room
            updateRoom()
            tellRoom(client)
        default: break
        }
    }

    // MARK: Camera and microphone (queue only)

    /// The phone has the Mac's camera or microphone switched on.
    var roomOn: Bool { lock.withLock { roomInUse } }

    private func startRoom() {
        let room = RoomCapture.shared
        room.onState = { part, state in
            self.queue.async {
                self.roomStates[part] = state
                // It stopped by itself: the phone has to switch it on again.
                if state == .denied || state == .none { self.clients.values.forEach { $0.room.remove(part) } }
                self.updateRoom()
                self.clients.values.filter(\.control).forEach(self.tellRoom)
            }
        }
        room.onPicture = { jpeg in
            self.queue.async {
                let frame = PhoneLinkWire.frame("V", jpeg)
                // Only into an empty queue, so Earshot's voice never waits behind pictures.
                for c in self.clients.values where c.control && c.room.contains(.camera) && !c.pictureOnTheWay && c.pending < 8_000 {
                    c.pictureOnTheWay = true
                    self.send(frame, to: c)
                }
            }
        }
        room.onSound = { pcm in
            self.queue.async {
                let frame = PhoneLinkWire.microphone(position: self.heard, pcm: pcm)
                self.heard += Int64(pcm.count / 2)
                for c in self.clients.values where c.control && c.room.contains(.mic) && c.pending < 40_000 {   // a picture and 0.2 s
                    self.send(frame, to: c)
                }
            }
        }
    }

    /// On while a connected, allowed phone wants it, and never longer.
    private func updateRoom() {
        let wanted = clients.values.filter(\.control).reduce(into: Set<RoomCapture.Part>()) { $0.formUnion($1.room) }
        for part in RoomCapture.Part.allCases { RoomCapture.shared.set(part, wanted.contains(part)) }
        lock.withLock { roomInUse = !wanted.isEmpty }
    }

    private func tellRoom(_ client: Client) {
        func state(_ p: RoomCapture.Part) -> String {
            let s = roomStates[p] ?? .off
            // Another phone's camera isn't this one's; a refusal is everybody's.
            if !client.room.contains(p) { return s == .denied || s == .none ? s.rawValue : "off" }
            return s == .off || s == .denied || s == .none ? "starting" : s.rawValue
        }
        send(PhoneLinkWire.json("R", ["camera": state(.camera), "mic": state(.mic),
                                      "n": client.roomRequest, "stops": roomStops]), to: client)
    }

    /// From Earshot's menu.
    func stopRoom() {
        queue.async {
            self.roomStops += 1
            for c in self.clients.values where c.control {
                c.room = []
                self.tellRoom(c)
            }
            self.updateRoom()
        }
    }

    /// Ends a link. What it had on stops now: the network can take long to call it closed.
    private func close(_ client: Client) {
        endControl(client)
        client.connection.cancel()
    }

    /// The phone left or may no longer control the Mac: everything it had on stops.
    private func endControl(_ client: Client) {
        guard client.control else { return }
        client.control = false
        client.room = []
        if client.dark {
            client.dark = false
            if !clients.values.contains(where: { $0.control && $0.dark }) {
                DispatchQueue.main.async { DarkScreen.endSoon() }
            }
        }
        PhoneControl.shared.releaseAll()
        updateRoom()
    }

    // MARK: Control from the phone

    private var asking = false              // queue only: one question at a time
    private var askAfter = Date.distantPast // queue only

    /// `on`: the phone may control the Mac. `ask`: it has to be allowed here first.
    /// `off`: Earshot itself lacks Accessibility.
    private func tellControl(_ client: Client) {
        let state = !AXIsProcessTrusted() ? "off" : client.control ? "on" : "ask"
        send(PhoneLinkWire.json("G", ["control": state, "fast": FastMode.on, "stops": roomStops]), to: client)
    }

    /// The phone asks once to be allowed; only a click on the Mac's own screen can say yes.
    private func askToAllow(_ key: Data, _ client: Client) {
        guard AXIsProcessTrusted(), !asking, Date() >= askAfter else { tellControl(client); return }
        asking = true
        Log.write("phone control: \(client.ip) asks to be allowed")
        // From the run loop, not a queue block: the main queue must keep running meanwhile.
        RunLoop.main.perform {
            let code = PhoneCode.of(key, nonce: client.nonce)
            let alert = NSAlert()
            alert.messageText = "Let your phone control this Mac? Its number is \(code)"
            alert.informativeText = "Taps, typing and desktop switches from the RustDesk Phone app then no longer wait for the picture, and the phone can switch on this Mac's camera and microphone. Allow this only if you just tapped Fast lane and your phone shows the same number, \(code). You can undo it in Earshot's menu."
            let allow = alert.addButton(withTitle: "Allow")
            let no = alert.addButton(withTitle: "Don't Allow")
            allow.keyEquivalent = ""     // a stray Return must not say yes
            no.keyEquivalent = "\u{1b}"
            alert.window.level = .floating
            let timeout = Timer(timeInterval: 60, repeats: false) { _ in NSApp.abortModal() }
            RunLoop.main.add(timeout, forMode: .common)
            NSApp.activate()
            let yes = alert.runModal() == .alertFirstButtonReturn
            timeout.invalidate()
            alert.window.orderOut(nil)
            self.queue.async {
                self.asking = false
                self.askAfter = Date().addingTimeInterval(yes ? 0 : 20)
                Log.write("phone control: \(yes ? "allowed" : "not allowed")")
                if yes, self.clients.values.contains(where: { $0 === client }), PhoneKeys.allow(key, ip: client.ip) {
                    // The key replaces this phone's old one: whoever got in with that is out.
                    for c in self.clients.values where c.ip == client.ip && c !== client && c.control {
                        self.endControl(c)
                        self.tellControl(c)
                    }
                    client.control = true
                }
                self.tellControl(client)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// From Earshot's menu: no phone may control the Mac until it's allowed again. Main thread.
    func forgetPhones() {
        PhoneKeys.forgetAll()
        FastMode.set(nil)
        DarkScreen.set(false)
        queue.async {
            for c in self.clients.values where c.control {
                self.endControl(c)
                self.tellControl(c)
            }
        }
    }

    private func countChanged() {
        lock.withLock { connectedCount = clients.count }
        DispatchQueue.main.async { self.onChange?() }
    }

    /// Queue only. Keeps count of what hasn't gone out yet, so a phone that stops
    /// reading can't make the Mac hold more and more audio.
    private func send(_ data: Data, to client: Client) {
        client.pending += data.count
        if client.pending > dropAbove {
            Log.write("phone link: \(client.ip) stopped reading; closing its link")
            close(client)
            return
        }
        client.connection.send(content: data, completion: .contentProcessed { [weak self] error in
            self?.queue.async {
                client.pending -= data.count
                if error != nil { self?.close(client) }
            }
        })
    }

    private func broadcast(_ data: Data, isAudio: Bool = false) {
        for c in clients.values {
            if isAudio {
                // Behind by more than 2 s: skip audio (the phone catches up) rather than queue it.
                if c.pending > skipAbove {
                    if !c.skipping { c.skipping = true; Log.write("phone link: \(c.ip) is behind; skipping audio") }
                    continue
                }
                c.skipping = false
            }
            send(data, to: c)
        }
    }

    // MARK: Audio and words

    /// Taps Earshot's finished sound (after speed and limiter, before the Mac's volume).
    /// Main thread.
    func attach(to node: AVAudioNode) {
        tapNode?.removeTap(onBus: 0)
        tapNode = node
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self, let ch = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            // Copy now: the buffer is reused once this returns.
            let samples = Array(UnsafeBufferPointer(start: ch[0], count: n))
            self.queue.async {
                let frame = samples.withUnsafeBufferPointer { PhoneLinkWire.audio(position: self.position, samples: $0) }
                self.position += Int64(n)
                self.lock.withLock {
                    self.sentPosition = self.position
                    self.lastTapAt = CFAbsoluteTimeGetCurrent()
                }
                // Only while it's heard on the phone: on the Mac, the phone gets nothing extra.
                guard !self.clients.isEmpty, self.lock.withLock({ self.mode == .phone }) else { return }
                self.broadcast(frame, isAudio: true)
            }
        }
    }

    /// The stream position being rendered now (the tap arrives in blocks, so this
    /// adds the time since the last block, up to one block).
    private func renderedNow() -> Int64 {
        lock.withLock {
            let since = max(0, CFAbsoluteTimeGetCurrent() - lastTapAt)
            return sentPosition + min(Int64(since * Double(PhoneLinkWire.rate)), 4800)
        }
    }

    /// Stream position of what is heard on the Mac now: rendered minus the device's delay.
    func heardPosition(delay: Double) -> Int64 {
        max(0, renderedNow() - Int64(max(0, delay) * Double(PhoneLinkWire.rate)))
    }

    /// Light `rect` once the phone's playback reaches `pos`. Main thread.
    func word(_ rect: CGRect, at pos: Int64) {
        guard phoneOnly else { return }
        let frame = PhoneLinkWire.json("W", ["pos": pos, "x": rect.minX, "y": rect.minY,
                                             "w": rect.width, "h": rect.height])
        queue.async { self.broadcast(frame) }
    }

    /// Reading stopped or jumped: the phone drops what it hasn't played yet, including
    /// late blocks from before this point.
    func flush() {
        guard connected else { return }
        let pos = renderedNow()
        queue.async { self.broadcast(PhoneLinkWire.json("F", ["pos": pos])) }
    }

    // MARK: Helpers

    /// The Mac's Tailscale IPv4 address: 100.64.0.0/10 on a utun (VPN) interface.
    static func tailscaleAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            defer { p = a.pointee.ifa_next }
            guard String(cString: a.pointee.ifa_name).hasPrefix("utun"),
                  let sa = a.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if PhoneLinkWire.isTailscale(ip) { return ip }
        }
        return nil
    }

    private static func lsofRustDesk() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-a", "-c", "RustDesk", "-iTCP", "-sTCP:ESTABLISHED", "-Fn"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
