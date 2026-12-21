import CoreAudio
import Foundation

/// Knows, at any moment, whether you're in a call or meeting (another app has
/// a microphone open). Checked when CoreAudio says a mic started or stopped
/// (and every 15 s as a net), off the main thread, so
/// every place that might make a sound can ask instantly, before it does.
@MainActor
final class CallWatch {
    static let shared = CallWatch()
    private var micInUse = false
    /// Someone is on a call. Not while Earshot is heard on the phone only: the Mac's
    /// microphone being in use doesn't reach the phone.
    var inCall: Bool { micInUse && !PhoneLink.shared.phoneOnly }
    /// Test only: act as if in a call.
    func debugSet(_ on: Bool) { micInUse = on }
    /// Run on the main thread when a call starts / ends.
    var onStart: [() -> Void] = []
    var onEnd: [() -> Void] = []
    private var timer: Timer?
    private var checking = false

    func start() {
        guard timer == nil else { return }
        check()
        // CoreAudio says when any microphone starts or stops being used; only
        // then is the (slower) per-app check run. A slow poll stays as a net.
        listenToMicrophones()
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var listening: [AudioObjectID] = []
    private let listenQueue = DispatchQueue(label: "earshot.callwatch")
    private lazy var micChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.check() } }
    }
    private lazy var devicesChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenToMicrophones(); self?.check() } }
    }
    private var watchingDeviceList = false

    private func listenToMicrophones() {
        var running = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        for id in listening { AudioObjectRemovePropertyListenerBlock(id, &running, listenQueue, micChanged) }
        listening = []
        if !watchingDeviceList {
            var list = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            watchingDeviceList = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &list, listenQueue, devicesChanged) == noErr
        }
        for id in CoreAudioQuery.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            where Self.hasInput(id) {
            if AudioObjectAddPropertyListenerBlock(id, &running, listenQueue, micChanged) == noErr { listening.append(id) }
        }
    }

    private static func hasInput(_ id: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private var lastCheck = Date.distantPast
    private var checkQueued = false

    private func check() {
        // Microphone events can come in bursts: at most one check a second.
        let wait = 1 - Date().timeIntervalSince(lastCheck)
        if wait > 0 {
            guard !checkQueued else { return }
            checkQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                MainActor.assumeIsolated { self?.checkQueued = false; self?.check() }
            }
            return
        }
        lastCheck = Date()
        guard !checking else { return }
        checking = true
        DispatchQueue.global(qos: .utility).async {
            let now = MediaControl.onCall()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.checking = false
                    guard now != self.micInUse else { return }
                    self.micInUse = now
                    Log.write(now ? "call: started (an app is using the microphone); staying silent" : "call: ended")
                    (now ? self.onStart : self.onEnd).forEach { $0() }
                }
            }
        }
    }
}
