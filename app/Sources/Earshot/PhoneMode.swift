import AppKit
import CoreAudio
import Darwin
import Foundation

/// Phone mode, with nothing installed: Earshot taps its own sound (a macOS audio tap) and
/// offers it as an input device named "Earshot Phone". RustDesk, set to that input, sends
/// it to a connected phone. The tap mutes Earshot on the Mac while something reads it, so
/// while the phone listens Earshot is heard on the phone only. RustDesk capturing sound
/// doesn't count as a call.
enum PhoneMode {
    static let rustDeskBundle = "com.carriez.rustdesk"
    static let deviceName = "Earshot Phone"
    static let deviceUID = "dev.naman.earshot.phone"

    nonisolated(unsafe) private static var tapID = AudioObjectID(kAudioObjectUnknown)
    nonisolated(unsafe) private static var aggregateID = AudioObjectID(kAudioObjectUnknown)
    nonisolated(unsafe) private static var lastFailure = ""

    /// A RustDesk session is open: RustDesk runs its connection manager (`--cm`) only
    /// while someone is connected.
    static var remoteSessionActive: Bool {
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == rustDeskBundle }
            .contains { arguments(of: $0.processIdentifier).contains("--cm") }
    }

    /// The phone is listening right now: a RustDesk session is open and something
    /// (RustDesk) is reading the Earshot Phone device, so the tap mutes the Mac.
    /// Off: macOS kills RustDesk (no audio-capture purpose string in its Info.plist) the
    /// moment it reads this device. Kept until Earshot streams to the phone app itself.
    static let enabled = false

    static var phoneListening: Bool {
        guard enabled else { return false }
        ensureDevice()
        guard aggregateID != kAudioObjectUnknown, remoteSessionActive else { return false }
        let running: UInt32 = CoreAudioQuery.get(aggregateID, kAudioDevicePropertyDeviceIsRunningSomewhere, 0) ?? 0
        return running != 0
    }

    /// Creates the tap and the "Earshot Phone" device once (they last until Earshot quits).
    static func ensureDevice() {
        guard enabled, aggregateID == kAudioObjectUnknown else { return }
        do { try build() } catch {
            let why = "\(error)"
            if why != lastFailure { Log.write("phone: no Earshot Phone device yet: \(why)"); lastFailure = why }
            teardown()
        }
    }

    struct Failure: Error, CustomStringConvertible { var description: String }

    private static func build() throws {
        var pid = ProcessInfo.processInfo.processIdentifier
        var me = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        guard me != kAudioObjectUnknown else { throw Failure(description: "Earshot has no audio process yet") }

        let tap = CATapDescription(stereoMixdownOfProcesses: [me])
        tap.name = "Earshot Phone tap"
        tap.isPrivate = false          // RustDesk, another app, reads it
        tap.muteBehavior = .mutedWhenTapped
        var status = AudioHardwareCreateProcessTap(tap, &tapID)
        guard status == noErr else { throw Failure(description: "create tap failed (\(status))") }

        let outputID = CoreAudioQuery.defaultOutputID
        guard let outputUID = CoreAudioQuery.string(outputID, kAudioDevicePropertyDeviceUID) else {
            throw Failure(description: "no output device")
        }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: deviceName,
            kAudioAggregateDeviceUIDKey: deviceUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: false,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        status = AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregateID)
        guard status == noErr else { throw Failure(description: "create device failed (\(status))") }
        Log.write("phone: \(deviceName) device ready (RustDesk sends it to the phone)")
    }

    static func teardown() {
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }          // executable path
        while i < size, buf[i] == 0 { i += 1 }          // padding
        var args: [String] = []
        while i < size, args.count < argc {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }
}
