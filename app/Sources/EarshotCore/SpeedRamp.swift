import Foundation

/// Speeds a long reading up as it goes: it starts at the normal speed and
/// climbs to a faster one, sentence by sentence. Each sentence is made at one
/// speed, so the climb is a series of steps too small to notice.
public struct SpeedRamp: Equatable, Sendable {
    /// Readings shorter than this (in seconds of listening) stay at the normal speed.
    public static let minimumSeconds = 45.0
    /// How much faster each second of listening gets: 0.01× every two seconds.
    public static let perSecond = 0.005
    /// Characters spoken in a second at 1×.
    static let charactersPerSecond = 15.0

    private var speeds: [Double]

    /// What's left to read from `start` takes long enough, at `speed`, for a climb.
    public static func isLong(_ lengths: [Int], from start: Int, at speed: Double) -> Bool {
        lengths.indices.contains(start)
            && Double(lengths[start...].reduce(0, +)) / (charactersPerSecond * max(speed, 0.1)) >= minimumSeconds
    }

    /// Climbs from `low` at sentence `start` to `high`. With `high` at or below
    /// `low` it stays at `low`: a climb never slows the reading down.
    public init(lengths: [Int], from start: Int, low: Double, high: Double) {
        let low = max(low, 0.1), high = max(high, low)
        var speeds = [Double](repeating: low, count: lengths.count)
        var seconds = 0.0
        for i in max(start, 0)..<max(lengths.count, start, 0) where i < lengths.count {
            speeds[i] = min(low + Self.perSecond * seconds, high)
            seconds += Double(lengths[i]) / (Self.charactersPerSecond * speeds[i])
        }
        self.speeds = speeds
    }

    /// The speed for sentence `i`.
    public func speed(at i: Int) -> Double {
        speeds.indices.contains(i) ? speeds[i] : speeds.last ?? 1
    }

    /// The settings a climb is made from: where it starts and what it climbs to.
    public struct Ends: Equatable, Sendable {
        public var normal, top: Double
        public init(normal: Double, top: Double) { self.normal = normal; self.top = top }
    }

    /// This climb after its settings changed at sentence `i`: a new normal speed
    /// is where the reading goes on from; a new top is climbed to from the speed
    /// heard now.
    public func remade(lengths: [Int], at i: Int, was: Ends, now: Ends) -> SpeedRamp {
        guard was != now else { return self }
        let low = was.normal != now.normal ? now.normal : max(now.normal, min(speed(at: i), now.top))
        return SpeedRamp(lengths: lengths, from: i, low: low, high: now.top)
    }

    /// The speeds after the faster or slower key is pressed during a climb.
    public struct Nudge: Equatable, Sendable {
        /// The normal speed, where climbs start, and the speed they climb to.
        public var normal, top: Double
        /// The speed this reading goes on from.
        public var heard: Double
    }

    /// What you hear always changes by `delta`. On the way up that moves the
    /// normal speed and the climb goes on to the same top; once at the top,
    /// it's the top that moves. With the normal speed over the top there's no
    /// climb: the normal speed moves, and takes the top along when it goes under it.
    public static func nudge(normal: Double, top: Double, heard: Double, by delta: Double,
                             within range: ClosedRange<Double> = 0.7...4.0) -> Nudge {
        func fit(_ x: Double) -> Double { (min(max(x, range.lowerBound), range.upperBound) * 20).rounded() / 20 }
        if normal > top + 0.01 {
            let normal = fit(normal + delta)
            return Nudge(normal: normal, top: min(top, normal), heard: normal)
        }
        if heard > top - 0.01 {
            let top = fit(top + delta)
            return Nudge(normal: min(normal, top), top: top, heard: top)
        }
        let normal = fit(normal + delta)
        return Nudge(normal: normal, top: top, heard: max(min(heard + delta, top), normal))
    }
}
