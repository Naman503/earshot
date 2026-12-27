import CoreGraphics

/// Which line a tap beside the text means.
public enum TapAim {
    /// How far above or below a line a tap still counts as on it.
    public static let level: CGFloat = 30
    /// How far to the side of the text a tap still means the line level with it.
    static let near: CGFloat = 100
    /// The same for a tap in the text's own column (a chat's empty margin is
    /// 100–370 px wide). Not on a whole page, where a sidebar may be closer.
    static let margin: CGFloat = 400
    /// The same to the right, where a short line ends long before the column does.
    static let pastShortLine: CGFloat = 900

    /// How far `line` is from a tap that isn't on it (smaller is better), or
    /// nil when the tap can't mean that line. Being level with it comes first:
    /// a full-width line below must not win from the short one tapped beside.
    public static func distance(to line: CGRect, from tap: CGPoint, inColumn: Bool) -> CGFloat? {
        let dx = max(line.minX - tap.x, 0, tap.x - line.maxX)
        let dy = max(line.minY - tap.y, 0, tap.y - line.maxY)
        guard dy <= level, dx <= (!inColumn ? near : tap.x > line.maxX ? pastShortLine : margin) else { return nil }
        return dy * 100 + dx
    }
}
