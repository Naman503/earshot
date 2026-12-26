import AVFoundation
import CoreImage
import EarshotCore
import ImageIO

/// The Mac's camera and microphone for the phone (PhoneLink decides who gets them).
/// Nothing is stored. Each runs only while asked for, so macOS's green or orange light
/// tells the truth.
final class RoomCapture: NSObject {
    static let shared = RoomCapture()

    enum Part: String, CaseIterable { case camera, mic }
    /// `ask`: macOS is asking on the Mac's screen. `denied`: refused there. `none`: no such device.
    enum State: String { case off, ask, starting, on, denied, none }

    /// From private queues.
    var onState: ((Part, State) -> Void)?
    var onPicture: ((Data) -> Void)?
    /// 16-bit little-endian mono at the link's rate.
    var onSound: ((Data) -> Void)?

    /// Starting a capture session blocks for a second or so.
    private let queue = DispatchQueue(label: "earshot.room", qos: .userInitiated)
    private let pictureQueue = DispatchQueue(label: "earshot.room.picture", qos: .userInitiated)
    private let soundQueue = DispatchQueue(label: "earshot.room.sound", qos: .userInitiated)
    // Queue only.
    private var wanted = Set<Part>()
    private var sessions: [Part: AVCaptureSession] = [:]
    // Picture queue only.
    private var lastPicture = 0.0
    private let ci = CIContext(options: [.cacheIntermediates: false])

    private static let width = 640, height = 360
    /// Small and slow enough to leave the Wi-Fi to the Mac's screen.
    private static let interval = 0.1

    override init() {
        super.init()
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] n in
                self?.queue.async { self?.lost(n.object as AnyObject?) }
            }
        }
    }

    func set(_ part: Part, _ on: Bool) {
        queue.async {
            guard on != self.wanted.contains(part) else { return }
            if on {
                self.wanted.insert(part)
                self.begin(part)
            } else {
                self.stop(part, .off)
            }
        }
    }

    // MARK: Queue only

    private func begin(_ part: Part) {
        let type: AVMediaType = part == .camera ? .video : .audio
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: start(part)
        case .notDetermined:
            onState?(part, .ask)
            AVCaptureDevice.requestAccess(for: type) { ok in
                self.queue.async {
                    // Switched off again while macOS was asking, or started meanwhile.
                    guard self.wanted.contains(part), self.sessions[part] == nil else { return }
                    if ok { self.start(part) } else { self.stop(part, .denied) }
                }
            }
        default: stop(part, .denied)
        }
    }

    private func start(_ part: Part) {
        guard sessions[part] == nil else { return }
        onState?(part, .starting)
        guard let device = part == .camera ? Self.camera : Self.microphone,
              let input = try? AVCaptureDeviceInput(device: device) else { stop(part, .none); return }
        let s = AVCaptureSession()
        s.beginConfiguration()
        let output: AVCaptureOutput
        switch part {
        case .camera:
            if s.canSetSessionPreset(.hd1280x720) { s.sessionPreset = .hd1280x720 }
            let o = AVCaptureVideoDataOutput()
            o.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                               kCVPixelBufferWidthKey as String: Self.width, kCVPixelBufferHeightKey as String: Self.height]
            o.alwaysDiscardsLateVideoFrames = true
            o.setSampleBufferDelegate(self, queue: pictureQueue)
            output = o
        case .mic:
            let o = AVCaptureAudioDataOutput()
            o.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: PhoneLinkWire.rate,
                               AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                               AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
            o.setSampleBufferDelegate(self, queue: soundQueue)
            output = o
        }
        guard s.canAddInput(input), s.canAddOutput(output) else { stop(part, .none); return }
        s.addInput(input)
        s.addOutput(output)
        s.commitConfiguration()
        sessions[part] = s
        s.startRunning()
        guard s.isRunning else { stop(part, .none); return }
        Log.write("room: \(part.rawValue) on for the phone (\(device.localizedName))")
        onState?(part, .on)
    }

    private func stop(_ part: Part, _ state: State) {
        wanted.remove(part)
        if let s = sessions.removeValue(forKey: part) {
            s.stopRunning()
            Log.write("room: \(part.rawValue) off")
        }
        if state != .off { Log.write("room: \(part.rawValue) can't start (\(state.rawValue))") }
        onState?(part, state)
    }

    /// The session failed, or its device is gone (the lid was closed, a cable pulled).
    private func lost(_ what: AnyObject?) {
        for (part, s) in sessions {
            let device = (s.inputs.first as? AVCaptureDeviceInput)?.device
            if what === s || (what != nil && what === device) { stop(part, .none) }
        }
    }

    // MARK: Devices

    private static var camera: AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
            .devices.first
    }

    /// The Mac's own first: opening earbuds' microphone would turn their music into a phone call.
    private static var microphone: AVCaptureDevice? {
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        return all.first { $0.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) } ?? AVCaptureDevice.default(for: .audio)
    }
}

extension RoomCapture: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastPicture >= Self.interval, let pixels = CMSampleBufferGetImageBuffer(sample),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
            lastPicture = now
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            if let jpeg = ci.jpegRepresentation(of: CIImage(cvPixelBuffer: pixels), colorSpace: space, options: [quality: 0.5]) {
                onPicture?(jpeg)
            }
        } else if let block = CMSampleBufferGetDataBuffer(sample) {
            var pcm = Data(count: CMBlockBufferGetDataLength(block))
            let n = pcm.count
            let ok = pcm.withUnsafeMutableBytes {
                $0.baseAddress.map { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: $0) == noErr } ?? false
            }
            if ok { onSound?(pcm) }
        }
    }
}
