import Foundation

/// How fast the voice is being made just now, to tell whether starting to play
/// would soon run dry. On a busy Mac a reading used to say its first few
/// words, fall silent for seconds, and only then go on.
public struct VoicePace {
    /// Seconds to make a character, and to say one.
    private var make: Double?
    private var say: Double?
    private var measuredAt = Date.distantPast
    /// The longest to hold back what's ready.
    public static let longestHold: TimeInterval = 3

    public init() {}

    /// A piece arrived: `took` seconds of the voice's time for `chars`,
    /// playing for `seconds`. `short`: the short first piece, where getting
    /// going counts for much of the time.
    public mutating func made(chars: Int, took: Double, seconds: Double, short: Bool = false, at now: Date = Date()) {
        guard chars > 0, took >= 0, seconds > 0 else { return }
        let old = now.timeIntervalSince(measuredAt) > 60
        let rate = took / Double(short ? chars + 40 : chars)
        // A first piece only counts when nothing better is known.
        if short, !old, make != nil { return }
        make = old ? rate : (make.map { ($0 + rate) / 2 } ?? rate)
        say = old ? seconds / Double(chars) : (say.map { ($0 + seconds / Double(chars)) / 2 } ?? seconds / Double(chars))
        measuredAt = now
    }

    /// Would playing `ready` seconds now run out before the next pieces (their
    /// lengths) are made? `elapsed`: how long the first of them has been in the making.
    public func runsDry(ready: Double, coming: [Int], elapsed: Double) -> Bool {
        guard let make, let say else { return false }
        var made = -elapsed, have = ready
        for chars in coming.prefix(3) {
            made += make * Double(chars)
            if made > have { return true }
            have += say * Double(chars)
        }
        return false
    }
}
