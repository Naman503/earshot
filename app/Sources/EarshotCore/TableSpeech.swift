import Foundation

/// Turns a table into lines that make sense by ear: every value comes with the
/// name of its row and column, instead of a run of loose cells.
public enum TableSpeech {
    /// One spoken line per row, in order; an empty line for a row with nothing
    /// to say. `header`: the first row holds the column names.
    ///
    /// Two columns:  "Speed: 0.4 seconds."
    /// More columns: "Kokoro. Memory: 840 MB. Start: 7 seconds."
    /// No header:    "Kokoro, 840 MB, 7 seconds"
    public static func lines(_ rows: [[String]], header: Bool) -> [String] {
        let rows = rows.map { $0.map(tidy) }
        guard header, let names = rows.first, rows.count > 1 else { return rows.map(joined) }
        return [joined(names)] + rows.dropFirst().map { row(of: $0, names: names) }
    }

    private static func row(of cells: [String], names: [String]) -> String {
        guard let title = cells.first else { return "" }
        // A row whose cells don't line up with the header (merged cells) can't
        // be labelled safely.
        guard cells.count == names.count, cells.count > 1 else { return joined(cells) }
        let values = zip(names, cells).dropFirst().filter { hasWords($0.1) }
        if cells.count == 2 {
            guard let value = values.first?.1 else { return sentence(title) }
            return sentence(hasWords(title) ? "\(stem(title)): \(value)" : value)
        }
        let labelled = values.map { name, value in sentence(hasWords(name) ? "\(stem(name)): \(value)" : value) }
        return ((hasWords(title) ? [sentence(title)] : []) + labelled).joined(separator: " ")
    }

    private static func joined(_ cells: [String]) -> String {
        cells.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static func tidy(_ cell: String) -> String {
        cell.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    /// False for an empty cell or a lone dash; true for a tick or a number.
    private static func hasWords(_ s: String) -> Bool {
        s.contains { !$0.isWhitespace && !"-–—".contains($0) }
    }

    private static func stem(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: ".:; "))
    }

    private static func sentence(_ s: String) -> String {
        s.last.map { ".!?…".contains($0) } == true ? s : s + "."
    }
}
