import AVFoundation
import CoreAudio

/// Where a voice conversation hears you: the Mac's microphone, or sound files in a test.
protocol TalkSource: AnyObject {
    /// 16 kHz mono, from a private queue.
    var onSamples: (([Int16]) -> Void)? { get set }
    /// The microphone is gone, or never started.
    var onLost: ((String) -> Void)? { get set }
    func start()
    func stop()
}

/// The Mac's own microphone, never the earbuds': opening theirs turns their sound into
/// a phone call. It runs only between `start` and `stop`, and nothing is stored.
final class TalkMic: NSObject, TalkSource, AVCaptureAudioDataOutputSampleBufferDelegate {
    var onSamples: (([Int16]) -> Void)?
    var onLost: ((String) -> Void)?

    static let rate = 16_000
    /// Starting and stopping block for a moment.
    private let queue = DispatchQueue(label: "earshot.talk.mic", qos: .userInitiated)
    private let soundQueue = DispatchQueue(label: "earshot.talk.sound", qos: .userInitiated)
    // Queue only.
    private var session: AVCaptureSession?
    private var observers: [NSObjectProtocol] = []

    static var device: AVCaptureDevice? {
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        func has(_ d: AVCaptureDevice, _ t: UInt32) -> Bool { d.transportType == Int32(bitPattern: t) }
        // With the lid closed there may be a wired one; never Bluetooth or a virtual one.
        return all.first { has($0, kAudioDeviceTransportTypeBuiltIn) } ?? all.first { has($0, kAudioDeviceTransportTypeUSB) }
    }

    func start() {
        queue.async { [self] in
            guard session == nil else { return }
            guard let device = Self.device, let input = try? AVCaptureDeviceInput(device: device) else {
                onLost?("No microphone to listen with")
                return
            }
            let s = AVCaptureSession(), output = AVCaptureAudioDataOutput()
            output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1,
                                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                                    AVLinearPCMIsNonInterleaved: false]
            output.setSampleBufferDelegate(self, queue: soundQueue)
            guard s.canAddInput(input), s.canAddOutput(output) else { onLost?("The microphone can't be used"); return }
            s.addInput(input)
            s.addOutput(output)
            session = s
            for (name, object) in [(AVCaptureSession.runtimeErrorNotification, s as AnyObject), (AVCaptureDevice.wasDisconnectedNotification, device)] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                    self?.queue.async { if self?.session != nil { self?.onLost?("The microphone stopped") } }
                })
            }
            s.startRunning()
            if s.isRunning { Log.write("talk: microphone on (\(device.localizedName))") } else { onLost?("The microphone didn't start") }
        }
    }

    func stop() {
        queue.async { [self] in
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let s = session else { return }
            session = nil
            s.stopRunning()
            Log.write("talk: microphone off")
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let bytes = CMBlockBufferGetDataLength(block)
        var samples = [Int16](repeating: 0, count: bytes / 2)
        let ok = samples.withUnsafeMutableBytes {
            $0.baseAddress.map { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes / 2 * 2, destination: $0) == noErr } ?? false
        }
        if ok { onSamples?(samples) }
    }
}

#if TEST_COMMANDS
/// Plays sound files into a conversation in real time, over a quiet room's noise.
final class TalkFiles: TalkSource, @unchecked Sendable {
    var onSamples: (([Int16]) -> Void)?
    var onLost: ((String) -> Void)?
    private let queue = DispatchQueue(label: "earshot.talk.files", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var waiting: [Int16] = []

    func play(_ path: String) {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatInt16, interleaved: true),
              file.processingFormat.sampleRate == Double(TalkMic.rate), file.processingFormat.channelCount == 1,
              let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: b)) != nil else { Log.write("talk-test: can't use \(path)"); return }
        let samples = Array(UnsafeBufferPointer(start: b.int16ChannelData![0], count: Int(b.frameLength)))
        queue.async { self.waiting += samples }
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.02, leeway: .milliseconds(1))
        t.setEventHandler { [self] in
            let next = waiting.prefix(320)
            waiting.removeFirst(next.count)
            onSamples?(next + (next.count..<320).map { _ in Int16.random(in: -25...25) })
        }
        timer = t
        t.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
}
#endif
