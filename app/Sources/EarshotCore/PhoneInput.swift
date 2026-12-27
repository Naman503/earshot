import CryptoKit
import Foundation

/// One touch, scroll or key from the RustDesk Phone app (an `I` frame), checked before
/// anything is posted. Whatever isn't listed here is refused.
public enum PhoneInput: Equatable {
    public enum Button: String, CaseIterable { case left, right, wheel, back, forward }
    public enum Phase: String { case press, down, up }
    public enum Modifier: String, CaseIterable { case ctrl, alt, shift, cmd }
    public enum Direction: String { case left, right, up, down }

    /// To a place on the display whose top-left corner is at `originX`, `originY`: 0 to 1 each way.
    case move(x: Double, y: Double, originX: Double, originY: Double)
    case moveBy(dx: Double, dy: Double)
    case button(Button, down: Bool, Set<Modifier>)
    /// Up and left are positive, as in CGEvent. Pixels, or lines.
    case scroll(dx: Int32, dy: Int32, pixels: Bool, Set<Modifier>)
    case key(code: UInt16, Phase, Set<Modifier>)
    case text(String)
    /// Desktop to the left or right, up for all windows, down for the app's windows.
    case desktop(Direction)
    /// Two fingers on a trackpad, at the pointer: how much bigger since the last one (0.1 is
    /// 10%, below 0 is smaller).
    case pinch(Double)
    case pinchEnded

    /// The most one pinch event may zoom: fingers send many small ones.
    public static let maxPinch = 0.5
    public static let maxText = 4000

    public init?(json: Data) {
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let type = o["t"] as? String else { return nil }
        func number(_ k: String) -> Double? {
            guard let v = (o[k] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
            return v
        }
        func whole(_ k: String, limit: Double) -> Int32 { Int32(max(-limit, min(limit, number(k) ?? 0))) }
        let names = o["m"] as? [String] ?? []
        let mods = Set(names.compactMap(Modifier.init(rawValue:)))
        guard mods.count == Set(names).count else { return nil }
        switch type {
        case "m":
            guard let x = number("x"), let y = number("y") else { return nil }
            self = .move(x: max(0, min(1, x)), y: max(0, min(1, y)),
                         originX: number("ox") ?? 0, originY: number("oy") ?? 0)
        case "r":
            self = .moveBy(dx: Double(whole("x", limit: 10000)), dy: Double(whole("y", limit: 10000)))
        case "b":
            guard let b = (o["b"] as? String).flatMap(Button.init(rawValue:)), let down = o["d"] as? Bool else { return nil }
            self = .button(b, down: down, mods)
        case "w":
            let pixels = o["px"] as? Bool ?? false
            let limit: Double = pixels ? 3000 : 50
            self = .scroll(dx: whole("x", limit: limit), dy: whole("y", limit: limit), pixels: pixels, mods)
        case "k":
            guard let code = number("c"), (0...126).contains(code), code == code.rounded(),
                  let phase = (o["p"] as? String).flatMap(Phase.init(rawValue:)) else { return nil }
            self = .key(code: UInt16(code), phase, mods)
        case "s":
            guard let s = o["s"] as? String, !s.isEmpty, s.utf16.count <= Self.maxText else { return nil }
            self = .text(s)
        case "d":
            guard let to = (o["to"] as? String).flatMap(Direction.init(rawValue:)) else { return nil }
            self = .desktop(to)
        case "z":
            if o["end"] as? Bool == true { self = .pinchEnded; return }
            guard let by = number("by") else { return nil }
            self = .pinch(max(-Self.maxPinch, min(Self.maxPinch, by)))
        default: return nil
        }
    }

    /// Text in pieces one key event can carry (20 UTF-16 units), never splitting a character,
    /// with new lines and tabs on their own.
    public static func pieces(_ text: String, max: Int = 20) -> [String] {
        var out: [String] = [], now = ""
        for c in text {
            if c.isNewline || c == "\t" {
                if !now.isEmpty { out.append(now); now = "" }
                out.append(c == "\t" ? "\t" : "\n")
            } else {
                if !now.isEmpty, now.utf16.count + c.utf16.count > max { out.append(now); now = "" }
                now.append(c)
            }
        }
        if !now.isEmpty { out.append(now) }
        return out
    }
}

/// The number the phone and the Mac both show for a key, so one app's request to control
/// the Mac can't pass for another's. The link's nonce makes it a new one on every connection.
public enum PhoneCode {
    public static func of(_ key: Data, nonce: Data) -> String {
        let h = SHA256.hash(data: key + nonce).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%06d", h % 1_000_000)
    }
}

/// Picks the screen mode for Fast mode: far fewer pixels to send, and room for every window.
public struct ScreenMode: Equatable {
    public let width, height, pixelWidth, pixelHeight: Int
    public let refresh: Double
    public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refresh: Double) {
        self.width = width; self.height = height
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.refresh = refresh
    }

    /// The smallest picture that has the same shape, is at least as roomy as now (so no
    /// window is squeezed) and has at most 60% of the pixels. Nil when there is none.
    /// `half`: the one nearest to half the pixels instead, sharper but slower.
    public static func fast(from modes: [ScreenMode], now: ScreenMode, half: Bool = false) -> Int? {
        let shape = Double(now.height) / Double(max(1, now.width))
        let pixels = now.pixelWidth * now.pixelHeight
        return modes.indices.filter { i in
            let m = modes[i]
            return m.width >= now.width && m.height >= now.height
                && abs(Double(m.height) / Double(max(1, m.width)) - shape) < 0.004
                && Double(m.pixelWidth * m.pixelHeight) <= 0.6 * Double(pixels)
        }.min { a, b in
            let (x, y) = (modes[a], modes[b])
            var (px, py) = (x.pixelWidth * x.pixelHeight, y.pixelWidth * y.pixelHeight)
            if half { (px, py) = (abs(px - pixels / 2), abs(py - pixels / 2)) }
            return px != py ? px < py : abs(x.refresh - 60) < abs(y.refresh - 60)
        }
    }
}
