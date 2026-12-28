import Foundation

/// Tells sound that may be speech from the room's own quiet, 20 ms at a time.
/// Cheap on purpose: the speech recogniser only runs while this is open, and it
/// decides whether there were words in it.
public struct SpeechGate: Sendable {
    /// Seconds of sound in one frame.
    public static let frame = 0.02
    /// How much louder than the room counts as sound, and the least that ever does (dB).
    static let above = 10.0, least = -52.0
    /// Of the last 8 frames, this many must be loud: a click or a key press isn't.
    static let window = 8, needed = 5

    /// The room's own level (dBFS).
    public private(set) var floor = -60.0
    public private(set) var isOpen = false
    /// Quiet since the last loud frame, while open (seconds).
    public private(set) var quiet: TimeInterval = 0
    private var recent: [Bool] = []

    public init() {}

    /// Takes the next frame's level; true when it opens the gate.
    public mutating func feed(_ level: Double) -> Bool {
        // A microphone just starting gives pure zeros: not a room this quiet.
        let db = max(-75, level.isFinite ? level : -75)
        // Something is loud a little below the level that opens the gate, so soft word ends count.
        let loud = db > max(floor + Self.above, Self.least) - (isOpen ? 3 : 0)
        // The room is what's quietest: down quickly, up slowly (slower still during speech).
        floor += db < floor ? (db - floor) * 0.2 : min(db - floor, (isOpen ? 1 : 3) * Self.frame)
        if isOpen {
            quiet = loud ? 0 : quiet + Self.frame
            return false
        }
        recent.append(loud)
        if recent.count > Self.window { recent.removeFirst() }
        guard recent.filter({ $0 }).count >= Self.needed else { return false }
        isOpen = true
        quiet = 0
        return true
    }

    public mutating func close() {
        isOpen = false
        quiet = 0
        recent = []
    }

    /// A frame's level in dB below full scale.
    public static func level(_ samples: some Collection<Int16>) -> Double {
        guard !samples.isEmpty else { return -.infinity }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return 10 * log10(sum / Double(samples.count) / (32768 * 32768))
    }
}
