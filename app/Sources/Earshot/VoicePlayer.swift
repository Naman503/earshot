import AVFoundation
import EarshotCore

/// Plays the voice from a `VoiceQueue`, which never skips a word when the Mac
/// stalls (see there).
@MainActor
final class VoicePlayer {
    let node: AVAudioSourceNode
    private let queue: VoiceQueue
    private var timer: DispatchSourceTimer?
    /// How long after it's handed over a frame is heard (set by `AudioOutput`).
    var latency: () -> Double = { 0 }

    init(format: AVAudioFormat) {
        let queue = VoiceQueue(rate: format.sampleRate)
        self.queue = queue
        node = AVAudioSourceNode(format: format) { silent, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            guard let out = list.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            queue.render(into: out, frames: Int(frames), at: Self.now)
            silent.pointee = false
            return noErr
        }
    }

    nonisolated static var now: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    var volume: Float = 1 { didSet { queue.setVolume(volume) } }

    /// Frames played so far, since the last `stop`.
    var position: Int { queue.position }
    /// The frame being heard now, `delay` seconds after it was handed over.
    func heard(delay: Double) -> Int? { queue.position(at: Self.now - delay) }
    /// Everything queued has been handed over.
    var isDry: Bool { queue.isDry }
    /// Nothing queued, and all of it reported as heard.
    var isEmpty: Bool { queue.isEmpty }

    /// `done` runs on the main thread once the last of it has been heard.
    func schedule(_ buffer: AVAudioPCMBuffer, done: (() -> Void)? = nil) {
        guard let data = buffer.floatChannelData else { return }
        queue.append(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)), done: done)
    }

    func scheduleSilence(frames: Int, done: (() -> Void)? = nil) {
        guard frames > 0 else { return }
        [Float](repeating: 0, count: frames).withUnsafeBufferPointer { queue.append($0, done: done) }
    }

    func play() {
        queue.setPlaying(true)
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.02, repeating: 0.02, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reportFinished() } }
        t.resume()
        timer = t
    }

    func pause() {
        queue.setPlaying(false)
        timer?.cancel()
        timer = nil
    }

    /// Stops and forgets what was queued, without calling anything back.
    func stop() {
        pause()
        queue.clear()
    }

    private func reportFinished() {
        guard !queue.isEmpty else { return }
        queue.takeFinished(at: Self.now - latency()).forEach { $0() }
    }
}
