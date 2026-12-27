import AVFoundation
import CoreAudio
import EarshotCore
import Foundation

/// An output device as Core Audio reports it.
struct OutputDevice: Identifiable, Hashable {
    var id: AudioDeviceID
    var uid: String
    var name: String
    var transport: UInt32
    /// Built-in output currently routed to the headphone jack.
    var builtInHeadphones: Bool

    var isBluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    /// Our best guess at "something in or on your ears".
    var isHeadphones: Bool { isBluetooth || builtInHeadphones || transport == kAudioDeviceTransportTypeUSB }

    var kind: String {
        if isBluetooth { return "Bluetooth" }
        if builtInHeadphones { return "Headphone jack" }
        if isBuiltIn { return "Mac speakers" }
        switch transport {
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "Display"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: return "Virtual"
        default: return "Other"
        }
    }
}

enum CoreAudioQuery {
    static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T) -> T? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }
        return err == noErr ? value : nil
    }

    static func array<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, ptr) == noErr else { return [] }
        let typed = ptr.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: count))
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static var outputDevices: [OutputDevice] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioDeviceID.self).compactMap { id in
            let streams = array(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput, of: AudioStreamID.self)
            guard !streams.isEmpty else { return nil }
            let transport: UInt32 = get(id, kAudioDevicePropertyTransportType, 0) ?? 0
            var headphones = false
            if transport == kAudioDeviceTransportTypeBuiltIn,
               let source: UInt32 = get(id, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput, 0) {
                headphones = source == 0x6864_706E  // 'hdpn'
            }
            return OutputDevice(id: id, uid: string(id, kAudioDevicePropertyDeviceUID) ?? "\(id)",
                                name: string(id, kAudioObjectPropertyName) ?? "Device \(id)",
                                transport: transport, builtInHeadphones: headphones)
        }
    }

    static var defaultOutputID: AudioDeviceID {
        Self.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0)) ?? 0
    }
}

/// Plays speech through AVAudioEngine: player → time-stretch → gain → limiter,
/// on a device chosen by the output policy.
@MainActor
final class AudioOutput: ObservableObject {
    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var defaultDeviceID: AudioDeviceID = 0
    /// Called when the device list or default changes (headphones on/off).
    var onRouteChange: (() -> Void)?
    /// The engine was stopped by the system and needs restarting.
    var onEngineReset: (() -> Void)?

    let engine = AVAudioEngine()
    let player: VoicePlayer
    let stretch = AVAudioUnitTimePitch()
    private let gain = AVAudioUnitEQ(numberOfBands: 0)
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    /// Earshot's finished sound, before the Mac's mixer: what the phone link sends.
    var phoneTapNode: AVAudioNode { limiter }
    /// Phone only: nothing reaches the Mac's output (the phone link taps before this).
    func setMacMuted(_ muted: Bool) { engine.mainMixerNode.outputVolume = muted ? 0 : 1 }
    private(set) var currentDevice: AudioDeviceID = 0
    /// When the output stream last opened (earbuds wake up during the first moments).
    private(set) var openedAt = Date.distantPast

    init() {
        player = VoicePlayer(format: format)
        engine.attach(player.node)
        engine.attach(stretch)
        engine.attach(gain)
        engine.attach(limiter)
        engine.connect(player.node, to: stretch, format: format)
        engine.connect(stretch, to: gain, format: format)
        engine.connect(gain, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        player.latency = { [weak self] in self?.outputLatency ?? 0 }
        refreshDevices()
        listen(kAudioHardwarePropertyDevices)
        listen(kAudioHardwarePropertyDefaultOutputDevice)
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            // macOS stopped the engine (earbuds renegotiated, another app changed
            // the format, a tap was added). Whoever is playing must restart it.
            Log.write("audio: engine configuration changed")
            MainActor.assumeIsolated {
                self?.currentDevice = 0  // forces a full restart on the next prepare
                self?.onEngineReset?()
            }
        }
    }

    private func listen(_ selector: AudioObjectPropertySelector) {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.refreshDevices()
                self?.onRouteChange?()
            }
        }
    }

    func refreshDevices() {
        devices = CoreAudioQuery.outputDevices
        defaultDeviceID = CoreAudioQuery.defaultOutputID
    }

    func isAllowed(_ device: OutputDevice, settings: Settings) -> Bool {
        switch settings.outputPolicy {
        case .anyDevice: true
        case .headphonesOnly: device.isHeadphones
        case .chosenDevices: settings.allowedDeviceUIDs.contains(device.uid)
        }
    }

    /// The device to speak on: the system default when it is allowed, else any
    /// other allowed device that is connected. Nil means stay quiet.
    func target(settings: Settings) -> OutputDevice? {
        refreshDevices()
        #if TEST_COMMANDS
        // Muted tests with no headphones around: a virtual output, never the speakers.
        if testVirtualOutput, let d = devices.first(where: { $0.transport == kAudioDeviceTransportTypeVirtual && !$0.name.hasPrefix("Background Music") }) { return d }
        #endif
        // Heard on the phone only: Earshot's sound goes over the phone link and the Mac's
        // mixer is at zero, so any real output will do (the Mac's own first).
        if PhoneLink.shared.phoneOnly || PhoneMode.phoneListening,
           let out = devices.first(where: { $0.isBuiltIn }) ?? devices.first(where: { $0.transport != kAudioDeviceTransportTypeVirtual && $0.transport != kAudioDeviceTransportTypeAggregate }) {
            if !lastWasPhone { Log.write("audio: phone listening, speaking to the phone only (Mac muted)") }
            lastWasPhone = true
            return out
        }
        lastWasPhone = false
        if !debugNothingAllowed {
            if let d = devices.first(where: { $0.id == defaultDeviceID }), isAllowed(d, settings: settings) { return d }
            if let d = devices.first(where: { isAllowed($0, settings: settings) && $0.transport != kAudioDeviceTransportTypeVirtual }) { return d }
        }
        // "Read anyway" for this tab: the Mac's own output when no allowed one is there.
        guard speakersAllowed else { return nil }
        if let d = devices.first(where: { $0.id == defaultDeviceID }), d.transport != kAudioDeviceTransportTypeVirtual { return d }
        return devices.first { $0.transport != kAudioDeviceTransportTypeVirtual }
    }

    private var lastWasPhone = false
    /// Set by the reader while "Read anyway" holds for the tab in front.
    var speakersAllowed = false
    #if TEST_COMMANDS
    var testVirtualOutput = false
    #endif
    /// Test only: behave as if no allowed output were connected.
    var debugNothingAllowed = false

    /// Opening Bluetooth earbuds takes 0.3–0.9 s. `openInBackground` does it
    /// here, off the main thread, so the text grab and the voice request aren't
    /// held up behind it; `prepare` and `shutdown` wait for an open in progress.
    private let openQueue = DispatchQueue(label: "earshot.audio-open", qos: .userInitiated)
    private let openedLock = NSLock()
    nonisolated(unsafe) private var openedInBackground: (id: AudioDeviceID, at: Date, name: String)?

    /// The device a background open is working on (main thread only).
    private var opening: AudioDeviceID?

    /// Starts opening `device` now, without waiting. Harmless if `prepare` follows.
    func openInBackground(device: OutputDevice) {
        guard device.id != currentDevice || !engine.isRunning, opening != device.id else { return }
        opening = device.id
        let engine = engine, id = device.id, name = "\(device.name) (\(device.kind))"
        nonisolated(unsafe) let unsafeEngine = engine
        openQueue.async { [weak self] in
            guard let self else { return }
            Self.open(unsafeEngine, on: id)
            guard unsafeEngine.isRunning else { return }
            self.openedLock.lock()
            self.openedInBackground = (id, Date(), name)
            self.openedLock.unlock()
        }
    }

    /// Waits for a background open, then takes over its result.
    private func settleBackgroundOpen() {
        openQueue.sync {}
        opening = nil
        openedLock.lock()
        let opened = openedInBackground
        openedInBackground = nil
        openedLock.unlock()
        if let opened, engine.isRunning {
            currentDevice = opened.id
            openedAt = opened.at
            Log.write("audio: playing on \(opened.name)")
        }
    }

    nonisolated private static func open(_ engine: AVAudioEngine, on id: AudioDeviceID) {
        engine.stop()
        var id = id
        if let unit = engine.outputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        engine.prepare()
        try? engine.start()
    }

    /// Test only: earbuds that take this much longer to open.
    var debugOpenDelay = 0.0

    /// Opens `device` without holding up the main thread (Bluetooth earbuds
    /// take up to 2 s to open; waiting for that on the main thread froze the
    /// app), then calls `done` on the main thread.
    func prepareAsync(device: OutputDevice, done: @escaping (Error?) -> Void) {
        if device.id == currentDevice, engine.isRunning, opening == nil {
            done(nil)
            return
        }
        openInBackground(device: device)
        let slow = debugOpenDelay
        openQueue.async {
            if slow > 0 { Thread.sleep(forTimeInterval: slow) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    do {
                        try self.prepare(device: device)  // the open is done: this no longer waits
                        done(nil)
                    } catch {
                        done(error)
                    }
                }
            }
        }
    }

    /// Starts the engine on `device`.
    func prepare(device: OutputDevice) throws {
        settleBackgroundOpen()
        if device.id != currentDevice || !engine.isRunning {
            engine.stop()
            var id = device.id
            if let unit = engine.outputNode.audioUnit {
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            currentDevice = device.id
            engine.prepare()
            try engine.start()
            openedAt = Date()
            Log.write("audio: playing on \(device.name) (\(device.kind))")
        }
    }

    func apply(speedStretch: Double, volume: Double) {
        stretch.rate = Float(max(0.5, min(speedStretch, 4)))
        // At 1× the stretch is switched off entirely: even "doing nothing" it
        // colours the voice, which is what made normal speed sound robotic.
        stretch.bypass = abs(speedStretch - 1) < 0.01
        // Up to 1 is plain volume; above it, boost up to +12 dB into the limiter.
        player.volume = Float(min(volume, 1))
        gain.globalGain = volume > 1 ? Float((volume - 1) * 12) : 0
    }

    /// The playable buffer, and how far the speech moved in it (seconds) from
    /// trimming silence, so word timings can follow.
    /// `tail`: silence kept after the last word (less where the sentence
    /// carries on in the next piece, so the join doesn't sound like a stop).
    func buffer(for audio: SpeechAudio, tail: Double = 0.14) -> (buffer: AVAudioPCMBuffer, shift: Double)? {
        var samples = audio.samples
        if audio.sampleRate != format.sampleRate {
            samples = Self.resample(samples, from: audio.sampleRate, to: format.sampleRate)
        }
        guard let kept = Self.speechBounds(samples, rate: format.sampleRate, tail: tail) else { return nil }
        samples = Array(samples[kept])
        let shift = -Double(kept.lowerBound) / format.sampleRate
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return (buf, shift)
    }

    /// How long after the player renders a sample it is heard (Bluetooth adds a lot).
    /// Measured once per device (Core Audio's own figures for the device,
    /// its stream and buffer), or the engine's estimate if that's larger.
    var outputLatency: Double {
        if latencyDevice != currentDevice {
            latencyDevice = currentDevice
            deviceLatency = Self.deviceLatency(currentDevice)
            Log.write("audio: output delay \(Int(max(deviceLatency, engine.outputNode.presentationLatency) * 1000)) ms, effects \(Int(effectsLatency * 1000)) ms (stretch \(Int(stretch.auAudioUnit.latency * 1000)), limiter \(Int(limiter.auAudioUnit.latency * 1000)))")
        }
        return max(deviceLatency, engine.outputNode.presentationLatency) + effectsLatency
    }

    /// Delay the time-stretch and limiter add (both look ahead in the audio).
    var effectsLatency: Double { (stretch.bypass ? 0 : stretch.auAudioUnit.latency) + gain.auAudioUnit.latency + limiter.auAudioUnit.latency }
    private var latencyDevice: AudioDeviceID = 0
    private var deviceLatency = 0.0

    private static func deviceLatency(_ id: AudioDeviceID) -> Double {
        guard id != 0 else { return 0 }
        let out = kAudioObjectPropertyScopeOutput
        let rate: Double = CoreAudioQuery.get(id, kAudioDevicePropertyNominalSampleRate, 0.0) ?? 0
        guard rate > 0 else { return 0 }
        let device: UInt32 = CoreAudioQuery.get(id, kAudioDevicePropertyLatency, scope: out, 0) ?? 0
        let safety: UInt32 = CoreAudioQuery.get(id, kAudioDevicePropertySafetyOffset, scope: out, 0) ?? 0
        let buffer: UInt32 = CoreAudioQuery.get(id, kAudioDevicePropertyBufferFrameSize, scope: out, 0) ?? 0
        let streams = CoreAudioQuery.array(id, kAudioDevicePropertyStreams, scope: out, of: AudioStreamID.self)
        let stream: UInt32 = streams.first.flatMap { CoreAudioQuery.get($0, kAudioStreamPropertyLatency, 0) } ?? 0
        var total = Double(device + safety + buffer + stream) / rate
        // Bluetooth earbuds play later than Core Audio reports (their own
        // buffering isn't in these figures): without this the highlight ran a
        // word or two ahead of the voice at fast speeds.
        let transport: UInt32 = CoreAudioQuery.get(id, kAudioDevicePropertyTransportType, 0) ?? 0
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE { total += 0.1 }
        return total
    }

    /// Closes the output. True if it was open.
    @discardableResult
    func shutdown() -> Bool {
        // An open still in progress: close once it's done, rather than make
        // the main thread wait for the earbuds.
        if opening != nil {
            openQueue.async { DispatchQueue.main.async { MainActor.assumeIsolated { _ = self.shutdown() } } }
            return false
        }
        settleBackgroundOpen()
        let wasRunning = engine.isRunning
        player.stop()
        engine.stop()
        currentDevice = 0
        return wasRunning
    }

    /// Keeps ~100 ms before and ~140 ms after speech so fast reading stays tight
    /// without clipping soft first sounds (s, f, h).
    static func trimSilence(_ s: [Float], rate: Double, threshold: Float = 0.003) -> [Float] {
        speechBounds(s, rate: rate, threshold: threshold).map { Array(s[$0]) } ?? []
    }

    static func speechBounds(_ s: [Float], rate: Double, threshold: Float = 0.003, tail: Double = 0.14) -> Range<Int>? {
        guard let first = s.firstIndex(where: { abs($0) > threshold }),
              let last = s.lastIndex(where: { abs($0) > threshold }) else { return nil }
        return max(0, first - Int(rate * 0.10))..<min(s.count, last + Int(rate * tail))
    }

    /// The quiet a piece begins with, before its first word (seconds).
    static func leadIn(_ buffer: AVAudioPCMBuffer, threshold: Float = 0.003) -> Double {
        guard let data = buffer.floatChannelData else { return 0 }
        let samples = UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))
        return samples.firstIndex { abs($0) > threshold }.map { Double($0) / buffer.format.sampleRate } ?? 0
    }

    nonisolated static func resample(_ s: [Float], from: Double, to: Double) -> [Float] {
        guard let inF = AVAudioFormat(standardFormatWithSampleRate: from, channels: 1),
              let outF = AVAudioFormat(standardFormatWithSampleRate: to, channels: 1),
              let conv = AVAudioConverter(from: inF, to: outF),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(s.count)),
              let outBuf = AVAudioPCMBuffer(pcmFormat: outF, frameCapacity: AVAudioFrameCount(Double(s.count) * to / from) + 1024)
        else { return s }
        inBuf.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        var fed = false
        conv.convert(to: outBuf, error: nil) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }

    /// Starts the player, and the engine first if the system stopped it
    /// (earbuds dropped, the output changed mid-way).
    @discardableResult
    func playSafely() -> Bool {
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch {
                Log.write("audio: engine wouldn't start (\(error.localizedDescription)); not playing")
                return false
            }
            Log.write("audio: engine had stopped; started it again before playing")
        }
        guard engine.isRunning else { return false }
        player.play()
        return true
    }
}
