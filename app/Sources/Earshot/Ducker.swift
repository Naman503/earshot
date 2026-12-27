import AudioToolbox
import CoreAudio
import Foundation

/// Turns every other app down while Earshot speaks, then back up.
///
/// A Core Audio process tap captures all audio except Earshot's own, muted at
/// the source while the tap is being read ("muted when tapped"); an aggregate
/// device re-plays it at a lower gain on the same output. Stopping the IO proc
/// hands the apps straight back to the hardware, so a crash can't leave them silent.
/// Needs the one-time "record this computer's audio" permission (macOS 14.2+).
@MainActor
final class Ducker {
    /// What the tap is made of. Setting it up or taking it down normally takes
    /// 0.1 s but can take seconds on a busy Mac, so both happen on `queue`,
    /// never on the main thread.
    private struct Tap: Sendable {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        nonisolated(unsafe) var procID: AudioDeviceIOProcID?
    }

    /// How a request to turn others down went.
    enum Outcome {
        /// Others are down (the tap was still there from before).
        case ready
        /// Others are down, and the output was just reconfigured: give the
        /// device a moment before starting speech.
        case fresh
        /// Nothing else is playing, or the request was dropped meanwhile.
        case nothingToDo
        /// Not possible: the caller can fall back to pausing.
        case unavailable
    }

    private enum Built: Sendable {
        case tap(Tap)
        case nothingPlaying
        case failed(String, retryable: Bool)
    }

    #if TEST_COMMANDS
    /// A Mac that takes this much longer to set the tap up.
    var testSlow = 0.0
    /// Set the tap up even with nothing playing.
    var testAlways = false
    #endif

    private let queue = DispatchQueue(label: "earshot.duck", qos: .userInitiated)
    private var tap: Tap?
    private var building = false
    /// Who asked while the tap was being built.
    private var waiting: [(Outcome) -> Void] = []
    private let gain = Gain()
    /// Others are, or are about to be, turned down.
    private(set) var active = false
    /// Set after a failure (e.g. permission denied) so callers can fall back to pausing.
    private(set) var unavailable = false

    /// Shared with the real-time IO thread.
    final class Gain: @unchecked Sendable {
        var current: Float = 1
        var target: Float = 1
        /// Per-sample step: a ~150 ms ramp at 48 kHz.
        let step: Float = 1.0 / 7200
    }

    /// Ducks other audio to `level` (0…1), if anything else is playing. `done`
    /// runs on the main thread: at once when the tap still exists, else once
    /// it's built.
    func duck(to level: Double, done: @escaping (Outcome) -> Void) {
        gain.target = Float(max(0, min(level, 1)))
        if tap != nil {
            active = true  // reuse the lingering tap: no device reconfiguration
            done(.ready)
            return
        }
        active = true
        waiting.append(done)
        guard !building else { return }
        building = true
        let gain = gain, unavailable = unavailable
        #if TEST_COMMANDS
        let slow = testSlow, always = testAlways
        #else
        let slow = 0.0, always = false
        #endif
        queue.async { [weak self] in
            let started = Date()
            let built: Built
            if slow > 0 { Thread.sleep(forTimeInterval: slow) }
            if !always, MediaControl.playingProcesses().isEmpty {
                built = .nothingPlaying
            } else if unavailable {
                built = .failed("", retryable: false)
            } else {
                built = Self.build(gain)
            }
            let took = Date().timeIntervalSince(started)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finish(built, took: took) } }
        }
    }

    private func finish(_ built: Built, took: TimeInterval) {
        building = false
        let outcome: Outcome
        switch built {
        case .tap(let new):
            tap = new
            Log.write("duck: other audio at \(Int(gain.target * 100))% (set up in \(Int(took * 1000)) ms)")
            outcome = active ? .fresh : .nothingToDo
            // The reading ended meanwhile: keep it a while, as after any other.
            if !active { linger() }
        case .nothingPlaying:
            active = false
            outcome = .nothingToDo
        case .failed(let why, let retryable):
            if !unavailable { Log.write("duck: unavailable (\(why)) — falling back to pausing") }
            // A missing permission or API failure sticks; a timing problem doesn't.
            unavailable = !retryable
            outcome = active ? .unavailable : .nothingToDo
            active = false
        }
        let callers = waiting
        waiting = []
        callers.forEach { $0(outcome) }
    }

    /// Fades other audio back up. The tap lingers (passing audio through at
    /// full volume) for a while, so the next reading doesn't reconfigure the
    /// output device — that reconfiguration is what swallowed first words.
    func release() {
        guard active else { return }
        gain.target = 1
        active = false
        linger()
    }

    private func linger() {
        releaseToken += 1
        let token = releaseToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, !self.active, token == self.releaseToken, let old = self.tap else { return }
            self.tap = nil
            self.queue.async { Self.takeDown(old) }
            Log.write("duck: released")
        }
    }

    private var releaseToken = 0

    /// Lets a later attempt try again (e.g. after the user grants permission).
    func resetAvailability() { unavailable = false }

    private struct Failure: Error, CustomStringConvertible {
        var description: String
        var retryable = false
    }

    nonisolated private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw Failure(description: "\(what) failed (\(status))") }
    }

    nonisolated private static func build(_ gain: Gain) -> Built {
        var made = Tap()
        gain.current = 1
        do {
            try build(gain, into: &made)
            return .tap(made)
        } catch {
            takeDown(made)
            return .failed("\(error)", retryable: (error as? Failure)?.retryable == true)
        }
    }

    nonisolated private static func build(_ gain: Gain, into made: inout Tap) throws {
        // Everything except Earshot itself.
        var pid = ProcessInfo.processInfo.processIdentifier
        var me = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &me)
        // Without our own process object the tap would swallow Earshot's speech too.
        guard me != kAudioObjectUnknown else { throw Failure(description: "Earshot has no audio process yet", retryable: true) }
        let excluded = [me]

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        description.name = "Earshot ducking"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &made.tapID), "create tap")

        let outputID = CoreAudioQuery.defaultOutputID
        guard let outputUID = CoreAudioQuery.string(outputID, kAudioDevicePropertyDeviceUID) else {
            throw Failure(description: "no output device")
        }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earshot Duck",
            kAudioAggregateDeviceUIDKey: "dev.naman.earshot.duck.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &made.aggregateID), "create aggregate")

        let status = AudioDeviceCreateIOProcIDWithBlock(&made.procID, made.aggregateID, nil) { _, input, _, output, _ in
            mix(input, into: output, gain: gain)
        }
        try check(status, "create IO proc")
        try check(AudioDeviceStart(made.aggregateID, made.procID), "start")
    }

    /// Copies the tapped audio to the output at the ramped gain (real-time thread).
    nonisolated private static func mix(_ input: UnsafePointer<AudioBufferList>, into output: UnsafeMutablePointer<AudioBufferList>, gain: Gain) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outs = UnsafeMutableAudioBufferListPointer(output)
        guard ins.count > 0 else { return }
        var g = gain.current
        for (i, out) in outs.enumerated() {
            guard let dst = out.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let src = ins[min(i, ins.count - 1)]
            let n = Int(min(out.mDataByteSize, src.mDataByteSize)) / MemoryLayout<Float>.size
            let outN = Int(out.mDataByteSize) / MemoryLayout<Float>.size
            g = gain.current
            if let s = src.mData?.assumingMemoryBound(to: Float.self) {
                for k in 0..<n {
                    if g < gain.target { g = min(g + gain.step, gain.target) } else if g > gain.target { g = max(g - gain.step, gain.target) }
                    dst[k] = s[k] * g
                }
            }
            if outN > n { (dst + n).update(repeating: 0, count: outN - n) }
        }
        gain.current = g
    }

    nonisolated private static func takeDown(_ old: Tap) {
        if old.aggregateID != kAudioObjectUnknown {
            if let procID = old.procID {
                AudioDeviceStop(old.aggregateID, procID)
                AudioDeviceDestroyIOProcID(old.aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(old.aggregateID)
        }
        if old.tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(old.tapID) }
    }
}
