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

    /// Earbuds may garble what comes right after their stream opens: the first
    /// word waits until they've had this long. By ear on OnePlus Buds 4 (28 Dec
    /// 2026, 12 tries): even 0.1 s kept the first word whole. The rest is margin.
    public static let earbudsWake: TimeInterval = 0.3
    /// Soft first sounds (s, f, h) begin this much before a word is loud enough to count.
    static let softStart: TimeInterval = 0.03

    /// Silence to add before the first word, `open` seconds after the output
    /// opened. `lead`: the quiet its own audio begins with, which passes the
    /// time just as well. `rate`: how much faster than made both are played.
    public static func quietFirst(open: TimeInterval, lead: TimeInterval, rate: Double = 1) -> TimeInterval {
        max(0, max(0.1, earbudsWake - open) * rate - max(0, lead - softStart))
    }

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
