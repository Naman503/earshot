import CoreAudio
import Foundation

/// "Sound on the phone only": keeps every Mac sound off the Mac and its earbuds while the
/// phone listens. Output and alert sound move to the Mac's own speakers, which are muted,
/// and the microphone moves to the Mac's own one, so nothing wakes the earbuds into call
/// mode. RustDesk still sends other apps' sound to the phone (it captures app audio, not
/// the speakers). Everything is put back on `release()`, and at the next launch if Earshot
/// stopped while engaged.
@MainActor
enum MacSilencer {
    private struct Saved: Codable {
        var output: String?
        var systemOutput: String?
        var input: String?
        var speakersMuted: UInt32
    }

    private static let key = "macSilencer.saved"
    private(set) static var engaged = false
    private static var listening = false

    static func engage() {
        guard !engaged else { return }
        guard let speakers = builtIn(output: true) else {
            Log.write("phone: can't silence the Mac (no built-in speakers found)")
            return
        }
        if UserDefaults.standard.data(forKey: key) == nil {
            let saved = Saved(output: uid(defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)),
                              systemOutput: uid(defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)),
                              input: uid(defaultDevice(kAudioHardwarePropertyDefaultInputDevice)),
                              speakersMuted: mute(of: speakers) ?? 0)
            UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: key)
        }
        engaged = true
        route(to: speakers)
        listenForChanges()
        if mute(of: speakers) == 1 {
            Log.write("phone: Mac sound off (speakers muted, earbuds left free); RustDesk still sends it to the phone")
        } else {
            Log.write("phone: Mac sound moved off the earbuds, but the speakers wouldn't mute")
        }
    }

    static func release() {
        guard engaged || UserDefaults.standard.data(forKey: key) != nil else { return }
        engaged = false
        restoreSaved()
    }

    /// At launch: put back what an earlier run changed and never restored (crash, force quit).
    static func restoreLeftover() {
        guard UserDefaults.standard.data(forKey: key) != nil else { return }
        Log.write("phone: restoring the Mac's sound settings left by an earlier run")
        restoreSaved()
    }

    private static func restoreSaved() {
        defer { UserDefaults.standard.removeObject(forKey: key) }
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        if let speakers = builtIn(output: true) { setMute(speakers, saved.speakersMuted) }
        if let id = device(uid: saved.output) { setDefault(kAudioHardwarePropertyDefaultOutputDevice, id) }
        if let id = device(uid: saved.systemOutput) { setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, id) }
        if let id = device(uid: saved.input) { setDefault(kAudioHardwarePropertyDefaultInputDevice, id) }
        Log.write("phone: Mac sound back (output \(saved.output ?? "?"), input \(saved.input ?? "?"))")
    }

    private static func route(to speakers: AudioDeviceID) {
        setDefault(kAudioHardwarePropertyDefaultOutputDevice, speakers)
        setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, speakers)
        setMute(speakers, 1)
        if let mic = builtIn(output: false) { setDefault(kAudioHardwarePropertyDefaultInputDevice, mic) }
    }

    /// Something else picked a device while engaged (earbuds reconnected, headphones
    /// plugged in): remember it as the one to go back to, then keep the Mac silent.
    private static func listenForChanges() {
        guard !listening else { return }
        listening = true
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
                         kAudioHardwarePropertyDefaultInputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { _, _ in
                MainActor.assumeIsolated { recheck(selector) }
            }
        }
    }

    private static func recheck(_ selector: AudioObjectPropertySelector) {
        guard engaged, let speakers = builtIn(output: true) else { return }
        let output = selector != kAudioHardwarePropertyDefaultInputDevice
        let wanted = output ? speakers : builtIn(output: false)
        let now = defaultDevice(selector)
        guard let wanted, now != wanted else {
            if output, mute(of: speakers) != 1 { setMute(speakers, 1) }
            return
        }
        if let data = UserDefaults.standard.data(forKey: key), var saved = try? JSONDecoder().decode(Saved.self, from: data) {
            switch selector {
            case kAudioHardwarePropertyDefaultOutputDevice: saved.output = uid(now)
            case kAudioHardwarePropertyDefaultSystemOutputDevice: saved.systemOutput = uid(now)
            default: saved.input = uid(now)
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: key)
        }
        Log.write("phone: \(uid(now) ?? "?") was picked while the phone listens; kept it for later, Mac stays silent")
        route(to: speakers)
    }

    // MARK: Core Audio

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        CoreAudioQuery.get(AudioObjectID(kAudioObjectSystemObject), selector, AudioDeviceID(0)) ?? 0
    }

    private static func setDefault(_ selector: AudioObjectPropertySelector, _ id: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value = id
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                                UInt32(MemoryLayout<AudioDeviceID>.size), &value)
        if status != noErr { Log.write("phone: couldn't set audio device (\(status))") }
    }

    private static func uid(_ id: AudioDeviceID) -> String? {
        id == 0 ? nil : CoreAudioQuery.string(id, kAudioDevicePropertyDeviceUID)
    }

    private static func device(uid: String?) -> AudioDeviceID? {
        guard let uid else { return nil }
        return CoreAudioQuery.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioDeviceID.self)
            .first { CoreAudioQuery.string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    /// The Mac's own speakers (output) or microphone (input).
    private static func builtIn(output: Bool) -> AudioDeviceID? {
        let scope = output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
        return CoreAudioQuery.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioDeviceID.self)
            .first { id in
                let transport: UInt32 = CoreAudioQuery.get(id, kAudioDevicePropertyTransportType, 0) ?? 0
                return transport == kAudioDeviceTransportTypeBuiltIn
                    && !CoreAudioQuery.array(id, kAudioDevicePropertyStreams, scope: scope, of: AudioStreamID.self).isEmpty
            }
    }

    private static func mute(of id: AudioDeviceID) -> UInt32? {
        CoreAudioQuery.get(id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, UInt32(0))
    }

    private static func setMute(_ id: AudioDeviceID, _ on: UInt32) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var value = on
        AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
