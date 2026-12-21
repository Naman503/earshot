import Foundation

/// Speeds a long reading up as it goes: it starts at one speed and climbs to
/// another sentence by sentence. Each sentence is made at one speed, so the
/// climb is a series of steps too small to notice.
public struct SpeedRamp: Equatable, Sendable {
    /// Readings shorter than this (in seconds of listening) stay at the normal speed.
    public static let minimumSeconds = 45.0
    /// How long the climb takes.
    public static let climbSeconds = 40.0
    /// Characters spoken in a second at 1×.
    static let charactersPerSecond = 15.0

    private var speeds: [Double]

    /// Nil when what's left to read from `start` is too short for a climb.
    /// A `low` above `high` starts at `high`: the reading never slows down.
    public init?(lengths: [Int], from start: Int, low: Double, high: Double) {
        let high = max(high, 0.1), low = min(max(low, 0.1), high)
        guard lengths.indices.contains(start),
              Double(lengths[start...].reduce(0, +)) / (Self.charactersPerSecond * low) >= Self.minimumSeconds else { return nil }
        var speeds = [Double](repeating: low, count: lengths.count)
        var seconds = 0.0
        for i in start..<lengths.count {
            speeds[i] = low + (high - low) * min(seconds / Self.climbSeconds, 1)
            seconds += Double(lengths[i]) / (Self.charactersPerSecond * speeds[i])
        }
        self.speeds = speeds
    }

    /// The speed for sentence `i`.
    public func speed(at i: Int) -> Double {
        speeds.indices.contains(i) ? speeds[i] : speeds.last ?? 1
    }

    /// Moves the whole climb up or down, keeping its shape.
    public mutating func shift(by delta: Double) {
        speeds = speeds.map { max(0.1, $0 + delta) }
    }
}
