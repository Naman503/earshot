import Foundation

/// How fast one sentence is spoken: it glides from the speed the one before it
/// ended at to its own, so a line of code (read fast) isn't a sudden leap.
public struct Pace: Hashable, Sendable {
    public var from, to: Double

    public init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }

    /// The same speed throughout.
    public init(_ speed: Double) { self.init(from: speed, to: speed) }

    /// How much the speed may change in a second of listening. The engine
    /// glides at the same rate (GLIDE in server.py).
    public static let glidePerSecond = 0.5

    /// Too close to hear a difference.
    public func isClose(to other: Pace) -> Bool { abs(from - other.from) < 0.01 && abs(to - other.to) < 0.01 }

    /// The pace of sentence `i` in a stretch of speech that starts at sentence
    /// `start`, when the sentences should be spoken at `targets`. A sentence too
    /// short to reach its speed ends part-way, and the next goes on from there.
    public static func of(_ i: Int, startingAt start: Int, targets: [Double], lengths: [Int]) -> Pace {
        guard targets.indices.contains(i), targets.count == lengths.count else { return Pace(targets.last ?? 1) }
        guard start >= 0, start < i else { return Pace(targets[i]) }
        var pace = Pace(targets[start])
        for j in (start + 1)...i {
            let from = pace.to, target = targets[j]
            let seconds = Double(lengths[j]) / (SpeedRamp.charactersPerSecond * max(from, target, 0.1))
            let room = glidePerSecond * seconds
            pace = Pace(from: from, to: from + min(max(target - from, -room), room))
        }
        return pace
    }
}
