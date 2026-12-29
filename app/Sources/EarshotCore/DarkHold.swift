/// Keeps a screen's backlight at zero, and knows what to put back. Told the brightness
/// about once a second, it answers what to set it to, if anything.
public struct DarkHold: Equatable {
    /// The brightness to go back to; kept over a crash, too. None while it was never seen
    /// lit: then whoever made it dark puts it back.
    public private(set) var saved: Float?
    public private(set) var on = false
    private var lit = 0
    private var puttingBack: Bool

    /// Something else may be fading the screen in: the brightest of the first ones counts.
    private static let settling = 5
    private static let dark: Float = 0.01

    /// `saved`: left by a crash.
    public init(saved: Float? = nil) {
        self.saved = saved
        puttingBack = saved != nil
    }

    /// Nothing to keep and nothing to put back.
    public var idle: Bool { !on && saved == nil }

    public mutating func set(_ v: Bool) {
        guard v != on else { return }
        on = v
        // Not put back yet (the lid was closed): that one still counts.
        lit = saved == nil ? 0 : Self.settling
        puttingBack = false
    }

    /// `now`: nil while the screen isn't there (lid closed).
    public mutating func look(_ now: Float?) -> Float? {
        guard let now else { return nil }
        if on {
            if lit < Self.settling, now >= Self.dark || lit > 0 {
                lit += 1
                if now >= Self.dark { saved = max(saved ?? 0, now) }
            }
            return now > 0 ? 0 : nil
        }
        guard let back = saved else { return nil }
        // Only seeing it lit says it worked: a sleeping screen takes nothing.
        if puttingBack, now >= Self.dark { saved = nil; return nil }
        puttingBack = true
        return back
    }
}
