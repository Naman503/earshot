import Foundation

/// Which desktop is showing: `at` counts from 0 at the left, full-screen apps included,
/// as Ctrl+Arrow walks through them.
public struct DesktopPlace: Equatable {
    public let at: Int, count: Int
    public init(at: Int, count: Int) { self.at = at; self.count = count }

    /// From the window server's list (one entry per display, or a single one when the
    /// displays share their desktops). Nil when it isn't clear which display is meant.
    public init?(displays: [[String: Any]], display uuid: String?) {
        let mine = displays.count == 1 ? displays.first
            : displays.first { ($0["Display Identifier"] as? String) == uuid && uuid != nil }
        func id(_ space: [String: Any]?) -> Int? { (space?["ManagedSpaceID"] as? NSNumber)?.intValue }
        guard let mine, let now = id(mine["Current Space"] as? [String: Any]),
              let all = mine["Spaces"] as? [[String: Any]],
              let at = all.firstIndex(where: { id($0) == now }) else { return nil }
        self.init(at: at, count: all.count)
    }
}
