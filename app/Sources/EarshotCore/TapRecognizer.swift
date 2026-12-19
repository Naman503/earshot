import CoreGraphics
import Foundation

/// A multi-finger tap on the trackpad: `fingers` touching together and lifted
/// quickly without moving, `taps` times in a row.
public struct TrackpadTap: Hashable, Codable, Sendable, Comparable {
    public var fingers: Int
    public var taps: Int
    public init(fingers: Int, taps: Int) { self.fingers = fingers; self.taps = taps }

    public static func < (a: Self, b: Self) -> Bool { (a.fingers, a.taps) < (b.fingers, b.taps) }

    public var label: String {
        let count = taps == 1 ? "Tap" : taps == 2 ? "Double-tap" : "Triple-tap"
        return "\(count) with \(fingers) fingers"
    }

    public static let all: [TrackpadTap] = (3...5).flatMap { f in (1...3).map { TrackpadTap(fingers: f, taps: $0) } }
}

/// Recognizes multi-finger taps from raw trackpad frames. Pure state machine:
/// feed frames, call `tick` periodically, collect the gestures returned.
public struct TapRecognizer {
    public struct Frame: Sendable {
        public var time: Double
        /// Normalized (0...1) positions of fingers currently touching.
        public var points: [CGPoint]
        public init(time: Double, points: [CGPoint]) { self.time = time; self.points = points }
    }

    public var minFingers = 3
    public var maxTapDuration = 0.35
    public var maxMovement = 0.04
    /// Most the fingers may travel over the whole touch (a swipe travels far).
    public var maxTravel = 0.06
    public var multiTapWindow = 0.30
    /// Highest bound tap count per finger count. A tap that could still become
    /// a longer bound sequence waits `multiTapWindow` for the next tap.
    public var maxTaps: [Int: Int] = [:]
    /// Finger counts whose single tap is reported at once, without waiting
    /// for more taps (the app sets this while their multi-taps would do
    /// nothing). If more taps do follow, the multi-tap is still reported.
    public var instant: Set<Int> = []

    private var touchStart: Double?
    private var maxFingers = 0
    private var anchor: CGPoint?
    private var anchorFingers = 0
    private var moved = 0.0
    /// Distance the fingers' centre travelled over the whole touch, frame to
    /// frame (skipping frames where fingers were added or lifted, where the
    /// centre jumps without anything moving).
    private var travel = 0.0
    private var last: (count: Int, centre: CGPoint)?
    /// `fired`: its single tap was already reported (an instant tap).
    private var pending: (fingers: Int, taps: Int, at: Double, fired: Bool)?

    public init() {}

    /// A first tap that is waiting to see if more taps follow (its finger
    /// count), so the app can get ready while it waits.
    public var waitingFirstTap: Int? { pending.flatMap { $0.taps == 1 ? $0.fingers : nil } }

    public mutating func feed(_ frame: Frame) -> [TrackpadTap] {
        var out = flush(now: frame.time, force: false)
        let n = frame.points.count
        if n > 0 {
            if touchStart == nil {
                touchStart = frame.time
                maxFingers = 0
                anchor = nil
                moved = 0
                travel = 0
                last = nil
            }
            let c = Self.centroid(frame.points)
            if let l = last, l.count == n { travel += hypot(c.x - l.centre.x, c.y - l.centre.y) }
            last = (n, c)
            if n > maxFingers {
                maxFingers = n
                anchor = c
                anchorFingers = n
            } else if n == anchorFingers, let a = anchor {
                moved = max(moved, hypot(c.x - a.x, c.y - a.y))
            }
            return out
        }
        // All fingers lifted.
        guard let start = touchStart else { return out }
        touchStart = nil
        // A quick desktop swipe has all fingers down only briefly; it must not
        // pass for a tap just because that moment was still.
        let isTap = maxFingers >= minFingers && frame.time - start <= maxTapDuration
            && moved <= maxMovement && travel <= maxTravel
        guard isTap else { pending = nil; return out }

        if let p = pending, p.fingers == maxFingers {
            pending = (p.fingers, p.taps + 1, frame.time, false)
        } else {
            if let p = pending, !p.fired { out.append(TrackpadTap(fingers: p.fingers, taps: p.taps)) }
            pending = (maxFingers, 1, frame.time, false)
            if instant.contains(maxFingers), (maxTaps[maxFingers] ?? 1) > 1 {
                out.append(TrackpadTap(fingers: maxFingers, taps: 1))
                pending?.fired = true
            }
        }
        if let p = pending, p.taps >= (maxTaps[p.fingers] ?? 1) {
            if !p.fired { out.append(TrackpadTap(fingers: p.fingers, taps: p.taps)) }
            pending = nil
            return out
        }
        return out
    }

    /// Emits a waiting single tap once the multi-tap window has passed.
    public mutating func tick(now: Double) -> [TrackpadTap] { flush(now: now, force: false) }

    private mutating func flush(now: Double, force: Bool) -> [TrackpadTap] {
        guard let p = pending, touchStart == nil, force || now - p.at > multiTapWindow else { return [] }
        pending = nil
        return p.fired ? [] : [TrackpadTap(fingers: p.fingers, taps: p.taps)]
    }

    static func centroid(_ pts: [CGPoint]) -> CGPoint {
        let sx = pts.reduce(0) { $0 + $1.x }, sy = pts.reduce(0) { $0 + $1.y }
        return CGPoint(x: sx / CGFloat(pts.count), y: sy / CGFloat(pts.count))
    }
}
