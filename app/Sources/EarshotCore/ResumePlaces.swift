import Foundation

/// Remembers where a reading was stopped, so reading the same text again
/// carries on from there. Kept small and saved between launches.
public struct ResumePlaces: Codable, Equatable, Sendable {
    public struct Place: Codable, Equatable, Sendable {
        public var index: Int
        public var total: Int
        public var at: Date
    }

    public private(set) var places: [String: Place] = [:]
    public init() {}

    /// A stable name for a text (the same across launches, unlike `hashValue`).
    public static func key(for chunks: [String]) -> String {
        var h: UInt64 = 0xcbf29ce484222325  // FNV-1a
        for chunk in chunks {
            for byte in chunk.utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
            h = (h ^ 0x0a) &* 0x100000001b3
        }
        return "\(chunks.count)-\(String(h, radix: 16))"
    }

    /// Notes that a reading of `total` pieces stopped at `index`. Stopping in
    /// the first sentence, on the last one, or in a very short text isn't
    /// worth coming back to, and forgets any earlier place.
    public mutating func remember(_ key: String, index: Int, total: Int, now: Date = Date(), keep: Int = 60) {
        guard total >= 4, index >= 1, index < total - 1 else { places[key] = nil; return }
        places[key] = Place(index: index, total: total, at: now)
        if places.count > keep {
            for old in places.sorted(by: { $0.value.at < $1.value.at }).prefix(places.count - keep) { places[old.key] = nil }
        }
    }

    public mutating func forget(_ key: String) { places[key] = nil }

    /// The sentence to carry on from, if this text was stopped part-way recently.
    public func place(for key: String, total: Int, now: Date = Date(), maxAge: TimeInterval = 7 * 86_400) -> Int? {
        guard let p = places[key], p.total == total, p.index < total, now.timeIntervalSince(p.at) <= maxAge else { return nil }
        return p.index
    }
}
