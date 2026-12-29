import Foundation

/// Earshot ⇄ RustDesk Phone link: the wire format.
///
/// One TCP stream over Tailscale. Every frame is a 1-byte type, a 4-byte big-endian
/// payload length, then the payload.
///
/// Mac → phone
/// - `H` hello (JSON): `{"v":1,"rate":24000,"channels":1,"screenW":…,"screenH":…,"audioFrom":"phone"}`
/// - `A` audio: 8-byte big-endian stream position (samples since the link opened), then
///   16-bit little-endian mono PCM at `rate`.
/// - `W` word (JSON): `{"pos":…,"x":…,"y":…,"w":…,"h":…}`: light this box (Mac screen points,
///   top-left origin) once the phone's playback reaches `pos`.
/// - `F` flush (JSON): `{"pos":…}`: reading stopped or jumped; drop unplayed audio and hide the box.
/// - `M` mode (JSON): `{"audioFrom":"phone"|"mac"}`.
/// - `Z` screen size changed (JSON): `{"screenW":…,"screenH":…}`.
/// - `G` control (JSON): `{"control":"on"|"ask"|"off","fast":…,"stops":…}`.
/// - `E` reading (JSON): `{"state":"idle"|"preparing"|"speaking"|"paused"}`.
/// - `D` desktop (JSON): `{"at":…,"count":…}`: the one showing, from 0 at the left. Count 0: not known.
///
/// - `B` backlight (JSON): `{"exposed":…}`: a screen at the Mac still shows the picture although the phone asked for dark.
/// - `R` room (JSON): `{"camera":…,"mic":…,"n":…,"stops":…}`; `n` is the request it answers, `stops`
///   goes up when the camera and microphone are turned off on the Mac. Each is `off`, `ask` (macOS is asking on the Mac's
///   screen), `starting`, `on`, `denied` or `none` (no such device).
/// - `V` a camera picture: JPEG. Only to a phone that asked for it.
/// - `L` the microphone, laid out as `A`. Only to a phone that asked for it.
///
/// Phone → Mac
/// - `S` set (JSON): `{"audioFrom":"phone"|"mac"}`.
/// - `P` ping (empty).
/// - `C` proof (JSON): `{"proof":…}`: HMAC-SHA256 of "earshot-control-1" and the hello's nonce.
/// - `K` ask to be allowed (JSON): `{"key":…}`: 32 random bytes the phone keeps.
/// - `I` input (JSON, see PhoneInput): only once control is on.
/// - `Q` Fast mode (JSON): `{"fast":…,"size":"medium"|"small"}`: only once control is on.
/// - `B` backlight (JSON): `{"dark":true|false}`: the laptop's own screen dark; only once control is on.
/// - `R` room (JSON): `{"camera":true|false,"mic":true|false,"n":…,"stops":…}`: only once control is
///   on. Refused with an old `stops`: sent before the phone knew it was turned off on the Mac.
/// - `Y` a camera picture arrived (empty): the Mac sends no other before that.
/// (Binary values are base64.)
public enum PhoneLinkWire {
    public static let port: UInt16 = 47120
    public static let rate = 24000
    /// Largest payload either side accepts (a second of audio is 48 KB).
    public static let maxPayload = 1 << 20

    public static func frame(_ type: Character, _ payload: Data) -> Data {
        var d = Data(capacity: 5 + payload.count)
        d.append(type.asciiValue ?? 0x3F)
        var n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    public static func json(_ type: Character, _ object: [String: Any]) -> Data {
        frame(type, (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
    }

    /// An audio frame: position, then the samples as 16-bit PCM (clipped).
    public static func audio(position: Int64, samples: UnsafeBufferPointer<Float>) -> Data {
        var payload = Data(capacity: 8 + samples.count * 2)
        var p = UInt64(bitPattern: position).bigEndian
        withUnsafeBytes(of: &p) { payload.append(contentsOf: $0) }
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let v = max(-1, min(1, samples[i]))
            pcm[i] = Int16((v * 32767).rounded()).littleEndian
        }
        pcm.withUnsafeBytes { payload.append(contentsOf: $0) }
        return frame("A", payload)
    }

    /// Microphone sound, already 16-bit little-endian mono at `rate`.
    public static func microphone(position: Int64, pcm: Data) -> Data {
        var payload = Data(capacity: 8 + pcm.count)
        var p = UInt64(bitPattern: position).bigEndian
        withUnsafeBytes(of: &p) { payload.append(contentsOf: $0) }
        payload.append(pcm)
        return frame("L", payload)
    }

    /// Splits complete frames off the front of `buffer`. Throws on a frame too big to be ours.
    public struct Parser {
        private var buffer = Data()
        public init() {}

        public mutating func feed(_ data: Data) throws -> [(type: Character, payload: Data)] {
            buffer.append(data)
            var out: [(Character, Data)] = []
            while buffer.count >= 5 {
                let start = buffer.startIndex
                let type = Character(UnicodeScalar(buffer[start]))
                let len = buffer[(start + 1)..<(start + 5)].reduce(0) { ($0 << 8) | Int($1) }
                guard len <= PhoneLinkWire.maxPayload else { throw WireError.tooBig(len) }
                guard buffer.count >= 5 + len else { break }
                out.append((type, Data(buffer[(start + 5)..<(start + 5 + len)])))
                buffer = Data(buffer[(start + 5 + len)...])
            }
            return out
        }
    }

    public enum WireError: Error { case tooBig(Int) }

    /// The phones RustDesk is serving right now, from
    /// `lsof -nP -a -c RustDesk -iTCP -sTCP:ESTABLISHED -Fn` output
    /// (lines like `n100.100.19.114:21118->100.95.162.61:35493`). Only Tailscale
    /// addresses (100.64.0.0/10) count: Tailscale vouches for who owns them.
    /// Only connections *to* RustDesk's direct-access port count (`listenPort`), not ones
    /// RustDesk opened itself (an ID server, or this Mac controlling another machine).
    public static func rustDeskPeers(lsofOutput: String, listenPort: Int = 21118) -> Set<String> {
        var peers = Set<String>()
        for line in lsofOutput.split(separator: "\n") where line.hasPrefix("n") {
            guard let arrow = line.range(of: "->") else { continue }
            let local = line[line.index(after: line.startIndex)..<arrow.lowerBound]
            guard let lc = local.lastIndex(of: ":"), Int(local[local.index(after: lc)...]) == listenPort else { continue }
            var remote = String(line[arrow.upperBound...])
            guard let colon = remote.lastIndex(of: ":") else { continue }
            remote = String(remote[..<colon])
            remote = remote.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
            if remote.hasPrefix("::ffff:") { remote = String(remote.dropFirst(7)) }
            if isTailscale(remote) { peers.insert(remote) }
        }
        return peers
    }

    /// 100.64.0.0/10, Tailscale's address range.
    public static func isTailscale(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }
}
