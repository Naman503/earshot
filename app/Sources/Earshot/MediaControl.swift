import AppKit
import CoreAudio
import Foundation

/// Finds apps that are playing audio (Core Audio process objects, macOS 14.2+)
/// and pauses / resumes them with the system play-pause media key.
@MainActor
final class MediaControl {
    private var pausedApps: [String] = []

    /// Bundle ids of other media apps currently sending audio to an output.
    static func playingApps() -> [String] { playingProcesses().map(\.id) }

    /// Media apps with an output stream running (it may be silent: a paused
    /// browser tab can keep its stream open for a while).
    nonisolated static func playingProcesses() -> [(object: AudioObjectID, id: String)] {
        let me = ProcessInfo.processInfo.processIdentifier
        return CoreAudioQuery.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
            .compactMap { obj -> (AudioObjectID, String)? in
                let running: UInt32 = CoreAudioQuery.get(obj, kAudioProcessPropertyIsRunningOutput, 0) ?? 0
                let pid: pid_t = CoreAudioQuery.get(obj, kAudioProcessPropertyPID, pid_t(0)) ?? 0
                guard running != 0, pid != me else { return nil }
                return (obj, CoreAudioQuery.string(obj, kAudioProcessPropertyBundleID) ?? "pid \(pid)")
            }
            .filter { isMedia($0.1) }
    }

    /// The loudest sample `processes` play during `window` seconds, heard
    /// through a private process tap (needs the audio recording permission).
    /// Nil when it couldn't listen.
    nonisolated static func peakLevel(of processes: [AudioObjectID], window: Double = 0.15) -> Float? {
        guard !processes.isEmpty else { return 0 }
        // Without the permission a tap still "works" but hears only silence.
        guard audioCaptureAllowed() else { return nil }
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "Earshot media check"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return nil }
        defer { AudioHardwareDestroyProcessTap(tap) }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earshot Media Check",
            kAudioAggregateDeviceUIDKey: "dev.naman.earshot.meter.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary, &device) == noErr else { return nil }
        defer { AudioHardwareDestroyAggregateDevice(device) }
        final class Peak: @unchecked Sendable { var value: Float = 0; var callbacks = 0 }
        let peak = Peak()
        var proc: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil, { _, input, _, _, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for k in 0..<Int(buffer.mDataByteSize) / MemoryLayout<Float>.size { peak.value = max(peak.value, abs(data[k])) }
            }
            peak.callbacks += 1
        }) == noErr, let proc else { return nil }
        defer { AudioDeviceDestroyIOProcID(device, proc) }
        guard AudioDeviceStart(device, proc) == noErr else { return nil }
        Thread.sleep(forTimeInterval: window)
        AudioDeviceStop(device, proc)
        return peak.callbacks > 0 ? peak.value : nil
    }

    /// Whether the "record this computer's audio" permission is granted
    /// (TCC's own preflight; there's no public call for this one).
    nonisolated static func audioCaptureAllowed() -> Bool {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
              let sym = dlsym(handle, "TCCAccessPreflight") else { return true }
        return unsafeBitCast(sym, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) == 0
    }

    /// The media apps actually making sound now. Falls back to "stream open"
    /// when it can't listen (no permission).
    nonisolated static func audibleApps() -> [String] {
        let candidates = playingProcesses()
        guard !candidates.isEmpty else { return [] }
        guard let peak = peakLevel(of: candidates.map(\.object)) else {
            Log.write("media: couldn't listen to \(candidates.map(\.id).joined(separator: ", ")); trusting its open stream")
            return candidates.map(\.id)
        }
        if peak < 0.002 {
            Log.write("media: \(candidates.map(\.id).joined(separator: ", ")) has a stream open but is silent — not pressing play/pause")
            return []
        }
        return candidates.map(\.id)
    }

    /// A video or music is audibly playing in another app (checked off the
    /// main thread: listening takes ~0.15 s). Things Earshot says on its own
    /// (session done, notifications) stay silent then: talking over a video
    /// and turning it down was disturbing.
    static func otherMediaAudible() async -> Bool {
        let apps = await Task.detached { audibleApps() }.value
        if !apps.isEmpty { Log.write("media: \(apps.joined(separator: ", ")) is playing — staying silent, card only") }
        return !apps.isEmpty
    }

    /// Whether a process sending audio is a media player that answers play/pause.
    /// System sounds don't: the notification chime (reported as a bare
    /// "systemsoundserverd") once counted as "playing", so the play/pause key
    /// went out with nothing playing and started paused music or a paused tab.
    nonisolated static func isMedia(_ id: String) -> Bool {
        guard id.contains("."), !id.hasPrefix("pid "), id != Bundle.main.bundleIdentifier else { return false }
        if id.hasPrefix("com.apple.") { return appleMedia.contains(id) }
        return !ignored.contains(id)
    }

    /// Apple's own processes that play media; every other com.apple one is a system sound.
    nonisolated private static let appleMedia: Set<String> = [
        "com.apple.Music", "com.apple.TV", "com.apple.podcasts", "com.apple.Safari",
        "com.apple.WebKit.GPU", "com.apple.WebKit.WebContent", "com.apple.QuickTimePlayerX",
        "com.apple.iBooksX", "com.apple.Photos", "com.apple.mediaplayback",
    ]

    /// True when another app is recording from a microphone (a call, a voice note).
    nonisolated static func onCall() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        return CoreAudioQuery.array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)
            .contains { obj in
                let input: UInt32 = CoreAudioQuery.get(obj, kAudioProcessPropertyIsRunningInput, 0) ?? 0
                let pid: pid_t = CoreAudioQuery.get(obj, kAudioProcessPropertyPID, pid_t(0)) ?? 0
                guard input != 0, pid != me else { return false }
                let bundle = CoreAudioQuery.string(obj, kAudioProcessPropertyBundleID) ?? ""
                // RustDesk capturing sound for a connected phone isn't a call.
                if bundle == PhoneMode.rustDeskBundle { return false }
                // Siri, dictation and system services briefly open the mic; they aren't calls.
                return !bundle.hasPrefix("com.apple.") || bundle == "com.apple.FaceTime"
            }
    }

    /// Third-party sound sources that never respond to play/pause.
    nonisolated private static let ignored: Set<String> = []

    /// Pauses whatever is playing. Returns true when something was paused.
    @discardableResult
    func pauseOthers() -> Bool {
        let playing = Self.audibleApps()
        guard !playing.isEmpty else { return false }
        Log.write("media: pausing \(playing.joined(separator: ", "))")
        Self.postPlayPause()
        pausedApps = playing
        return true
    }

    /// Resumes what `pauseOthers` paused, unless the user already restarted it.
    func resumeOthers() {
        guard !pausedApps.isEmpty else { return }
        let apps = pausedApps
        pausedApps = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            // Someone already restarted it (or something else plays): leave it.
            let open = Self.playingProcesses().filter { apps.contains($0.id) }
            if !open.isEmpty, (Self.peakLevel(of: open.map(\.object)) ?? 1) >= 0.002 { return }
            Log.write("media: resuming \(apps.joined(separator: ", "))")
            Self.postPlayPause()
        }
    }

    var hasPaused: Bool { !pausedApps.isEmpty }

    /// The play/pause key was just pressed by Earshot, for another app's sake.
    nonisolated static var isPressingKey: Bool { ProcessInfo.processInfo.systemUptime - pressedKeyAt < 0.7 }
    nonisolated(unsafe) private static var pressedKeyAt: TimeInterval = -1

    static func postPlayPause() {
        pressedKeyAt = ProcessInfo.processInfo.systemUptime
        press(.playPause)
    }

    enum Key: Int { case playPause = 16, next = 17, previous = 18 }  // NX_KEYTYPE_PLAY, _NEXT, _PREVIOUS

    /// A media key down and up, as system-defined events (needs Accessibility).
    static func press(_ key: Key) {
        for down in [true, false] {
            let flags = down ? 0xA00 : 0xB00
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                                           timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                           data1: (key.rawValue << 16) | flags, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
