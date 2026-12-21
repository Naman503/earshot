import Foundation

/// Eases a long reading in: it starts a little under your normal speed and
/// climbs to it sentence by sentence. Each sentence is made at one speed, so
/// the climb is a series of steps too small to notice.
public struct SpeedRamp: Equatable, Sendable {
    /// Share of the normal speed the first sentence is read at.
    public static let startShares: ClosedRange<Double> = 0.6...0.95
    /// Readings shorter than this (in seconds of listening) aren't eased.
    public static let minimumSeconds = 45.0
    /// How long the climb takes.
    public static let climbSeconds = 40.0
    /// Characters spoken in a second at 1×.
    static let charactersPerSecond = 15.0

    private let shares: [Double]

    /// Nil when what's left to read from `start` is too short to ease in.
    public init?(lengths: [Int], from start: Int, speed: Double, startShare: Double) {
        let pace = Self.charactersPerSecond * max(speed, 0.1)
        guard lengths.indices.contains(start),
              Double(lengths[start...].reduce(0, +)) / pace >= Self.minimumSeconds else { return nil }
        let low = min(max(startShare, Self.startShares.lowerBound), Self.startShares.upperBound)
        var shares = [Double](repeating: low, count: lengths.count)
        var seconds = 0.0
        for i in start..<lengths.count {
            shares[i] = low + (1 - low) * min(seconds / Self.climbSeconds, 1)
            seconds += Double(lengths[i]) / pace
        }
        self.shares = shares
    }

    /// What to multiply the normal speed by for sentence `i`.
    public func share(at i: Int) -> Double {
        shares.indices.contains(i) ? shares[i] : 1
    }
}
