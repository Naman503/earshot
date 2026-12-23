import Foundation

/// Error output made safe for the log: where it went wrong and the kind of
/// error stay, the rest (which may be the text being read) becomes a length.
public enum LogText {
    public static func withoutContent(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.wholeMatch(of: #/File "[^"]*", line \d+(, in [\w<>.]+)?/#) != nil || s == "Traceback (most recent call last):" {
                return s
            }
            if let m = s.prefixMatch(of: #/[A-Za-z_][\w.]*(Error|Exception|Interrupt|Exit)(?=:|$)/#) {
                let rest = s[m.range.upperBound...].dropFirst(2)
                return rest.isEmpty ? String(m.output.0) : "\(m.output.0): [\(rest.count) chars]"
            }
            return "[\(s.count) chars]"
        }.joined(separator: "\n")
    }
}
