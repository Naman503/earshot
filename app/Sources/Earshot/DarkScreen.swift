import AppKit
import EarshotCore

/// The laptop's own backlight at zero while the phone works on the Mac in private, so nobody
/// passing by sees anything, not even while the screen changes size. The picture sent to the
/// phone stays as it is. RustDesk's privacy mode makes the picture black on other screens and
/// holds back the Mac's keyboard. Main thread.
enum DarkScreen {
    private static let key = "darkScreenBrightness"
    private static var hold = DarkHold()
    private static var timer: Timer?
    private static var ending: DispatchWorkItem?
    private static var guardian: Process?

    /// Some screen at the Mac still shows the work: RustDesk can't turn every kind black.
    private(set) static var exposed = false
    static var onExposed: ((Bool) -> Void)?
    private static var litLooks = 0

    static func set(_ want: Bool) {
        ending?.cancel(); ending = nil
        guard want != hold.on else { return }
        hold.set(want)
        Log.write("private: laptop screen \(want ? "dark" : "back")")
        litLooks = 0
        look()
        watch()
    }

    /// The phone is gone without a word, maybe only for a moment. RustDesk takes up to 30 s to
    /// notice and let it in again: the screen must not light up for that.
    static func endSoon() {
        guard hold.on, ending == nil else { return }
        let w = DispatchWorkItem { set(false) }
        ending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: w)
    }

    /// At launch: after a crash the screen can still be dark.
    static func restore() {
        guard let v = UserDefaults.standard.object(forKey: key) as? Float else { return }
        hold = DarkHold(saved: v)
        look()
        watch()
    }

    /// The Mac's light sensor, a key or another app can turn it up again; and with the lid
    /// closed there's nothing to turn until it opens.
    private static func watch() {
        guard !hold.idle else {
            timer?.invalidate(); timer = nil
            guardian?.terminate(); guardian = nil
            return
        }
        if hold.on, guardian?.isRunning != true { startGuardian() }
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { _ in look(); watch() }
        t.tolerance = 0.2
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    private static func look() {
        let was = hold.saved
        let to = hold.look(brightness)
        // Written down before it goes dark.
        if hold.saved != was {
            if let s = hold.saved { UserDefaults.standard.set(s, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
            UserDefaults.standard.synchronize()
        }
        if let to { brightness = to }
        // A few in a row: RustDesk needs a moment after a screen came or changed its size.
        litLooks = hold.on && showing ? litLooks + 1 : 0
        let now = litLooks >= 4
        if now != exposed {
            exposed = now
            if now { Log.write("private: another screen still shows the picture") }
            onExposed?(now)
        }
    }

    // MARK: Other screens

    private static var screens: [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// A screen that is neither black (RustDesk's doing) nor without backlight (ours).
    private static var showing: Bool {
        let level = brightness
        return screens.contains { d in
            if CGDisplayIsAsleep(d) != 0 { return false }
            if CGDisplayIsBuiltin(d) != 0, let level, level < 0.01 { return false }
            let size = CGDisplayGammaTableCapacity(d)
            guard size > 0 else { return true }
            var r = [CGGammaValue](repeating: 1, count: Int(size)), g = r, b = r, n: UInt32 = 0
            guard CGGetDisplayTransferByTable(d, size, &r, &g, &b, &n) == .success, n > 0 else { return true }
            return (r.prefix(Int(n)) + g.prefix(Int(n)) + b.prefix(Int(n))).contains { $0 > 0.01 }
        }
    }

    // MARK: If Earshot itself dies

    static let guardianFlag = "--dark-screen-guardian"

    /// Brightness outlives the app that set it. A second, tiny process waits for this one to
    /// end and then puts it back.
    private static func startGuardian() {
        guard let exe = Bundle.main.executableURL else { return }
        let p = Process()
        p.executableURL = exe
        p.arguments = [guardianFlag, String(getpid())]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); guardian = p } catch { Log.write("private: no guardian (\(error.localizedDescription))") }
    }

    /// The whole life of that process.
    static func guardBrightness(of app: pid_t) -> Never {
        let gone = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(identifier: app, eventMask: .exit, queue: .global())
        source.setEventHandler { gone.signal() }
        source.resume()
        // It may have ended before anyone listened.
        while getppid() == app { if gone.wait(timeout: .now() + 5) == .success { break } }
        for _ in 0..<1800 {
            Thread.sleep(forTimeInterval: 1)
            // Started again: it does this itself.
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            if others.contains(where: { $0.processIdentifier != app && $0.processIdentifier != getpid() && !$0.isTerminated }) { break }
            guard let back = UserDefaults.standard.object(forKey: key) as? Float else { break }
            guard let now = brightness else { continue }    // lid closed
            if now >= 0.01 { UserDefaults.standard.removeObject(forKey: key); break }
            brightness = back
        }
        UserDefaults.standard.synchronize()
        exit(0)
    }

    // MARK: Backlight (macOS has no public way to it)

    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)

    private static var brightness: Float? {
        get {
            typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
            guard let lib, let f = dlsym(lib, "DisplayServicesGetBrightness"),
                  let d = screens.first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return nil }
            var v: Float = 0
            return unsafeBitCast(f, to: Get.self)(d, &v) == 0 ? v : nil
        }
        set {
            typealias Set = @convention(c) (UInt32, Float) -> Int32
            guard let newValue, let lib, let f = dlsym(lib, "DisplayServicesSetBrightness"),
                  let d = screens.first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return }
            _ = unsafeBitCast(f, to: Set.self)(d, newValue)
        }
    }
}
