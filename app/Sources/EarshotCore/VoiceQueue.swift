import Foundation
import os

/// The voice waiting to be played, handed to the audio thread as it asks.
///
/// Unlike AVAudioPlayerNode, which plays to the clock, this never drops
/// anything: when the Mac stalls (out of memory, overloaded), the player node
/// threw away the audio that was due meanwhile, so words went missing and the
/// voice came back further on. Here the voice just carries on where it was.
/// It also knows exactly how much has been played and when, so the highlight
/// needs no guesses about gaps.
public final class VoiceQueue: @unchecked Sendable {
    private struct Piece {
        let samples: UnsafeMutablePointer<Float>
        let count: Int
        let start: Int
        let done: (() -> Void)?
    }
    /// One call from the audio thread: at `time`, `count` frames from `from` on.
    private struct Mark { var time = 0.0, from = 0, count = 0 }

    private let rate: Double
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Everything below is only touched with the lock held.
    private var pieces: [Piece] = []
    private var current = 0  // the piece being played
    private var queued = 0
    private var played = 0
    private var playing = false
    private var volume: Float = 1
    private let marks: UnsafeMutablePointer<Mark>
    private var marked = 0
    private static let markCount = 1024  // over 5 s of history

    public init(rate: Double) {
        self.rate = rate
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        marks = .allocate(capacity: Self.markCount)
        marks.initialize(repeating: Mark(), count: Self.markCount)
    }

    deinit {
        pieces.forEach { $0.samples.deallocate() }
        marks.deallocate()
        lock.deallocate()
    }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return body()
    }

    // MARK: Main thread

    /// `done` is returned by `takeFinished` once the piece has been heard.
    public func append(_ samples: UnsafeBufferPointer<Float>, done: (() -> Void)? = nil) {
        guard let from = samples.baseAddress, samples.count > 0 else { return }
        let copy = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
        copy.initialize(from: from, count: samples.count)
        locked {
            pieces.append(Piece(samples: copy, count: samples.count, start: queued, done: done))
            queued += samples.count
        }
    }

    public func setPlaying(_ on: Bool) { locked { playing = on } }
    public func setVolume(_ v: Float) { locked { volume = v } }

    /// Forgets everything and starts counting from 0 again.
    public func clear() {
        let old = locked { () -> [Piece] in
            defer { pieces = []; current = 0; queued = 0; played = 0; marked = 0 }
            return pieces
        }
        old.forEach { $0.samples.deallocate() }
    }

    /// Frames handed to the audio thread so far.
    public var position: Int { locked { played } }
    /// Nothing left to hand over.
    public var isDry: Bool { locked { played >= queued } }
    public var isEmpty: Bool { locked { pieces.isEmpty } }

    /// The frame that was handed over at `time` (in the audio thread's clock).
    /// Stands still through gaps and stalls. Below 0: that was still what played
    /// before `clear` (it's on its way to the earbuds). Nil: nothing handed over yet.
    public func position(at time: Double) -> Int? { locked { place(at: time) } }

    private func place(at time: Double) -> Int? {
        var n = marked - 1
        let oldest = max(0, marked - Self.markCount)
        while n >= oldest {
            let m = marks[n % Self.markCount]
            if m.time <= time { return m.from + min(m.count, Int((time - m.time) * rate)) }
            n -= 1
        }
        guard marked > 0 else { return nil }
        let first = marks[oldest % Self.markCount]
        return first.from - (oldest == 0 ? Int((first.time - time) * rate) : 0)
    }

    /// What to call for the pieces that had been played to their end by `time`.
    public func takeFinished(at time: Double) -> [() -> Void] {
        let over = locked { () -> [Piece] in
            guard let at = place(at: time) else { return [] }
            let n = pieces.prefix { $0.start + $0.count <= at }.count
            defer { pieces.removeFirst(n); current -= n }
            return Array(pieces.prefix(n))
        }
        over.forEach { $0.samples.deallocate() }
        return over.compactMap(\.done)
    }

    // MARK: Audio thread

    /// Fills `out`: voice while there is some, silence otherwise. The lock is
    /// only ever held for microseconds, and whoever holds it gets this thread's
    /// priority meanwhile; giving up instead would be heard as a click.
    public func render(into out: UnsafeMutablePointer<Float>, frames: Int, at time: Double) {
        var made = 0
        os_unfair_lock_lock(lock)
        if playing {
            let from = played
            while made < frames, current < pieces.count {
                let p = pieces[current]
                let offset = played - p.start
                let n = min(frames - made, p.count - offset)
                let src = p.samples + offset, dst = out + made
                for i in 0..<n { dst[i] = src[i] * volume }
                made += n
                played += n
                if offset + n == p.count { current += 1 }
            }
            marks[marked % Self.markCount] = Mark(time: time, from: from, count: made)
            marked += 1
        }
        os_unfair_lock_unlock(lock)
        for i in made..<max(made, frames) { out[i] = 0 }
    }
}
