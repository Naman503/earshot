import AppKit
import EarshotCore

/// Reads which desktop is showing; never changes it. macOS has no public way to ask.
enum Desktops {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Copy = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static let calls: (Connection, Copy)? = {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let c = dlsym(lib, "SLSMainConnectionID"), let f = dlsym(lib, "SLSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(c, to: Connection.self), unsafeBitCast(f, to: Copy.self))
    }()

    /// On the display with the pointer: that's the one Ctrl+Arrow switches. Any thread.
    static var place: DesktopPlace? {
        guard let calls, let all = calls.1(calls.0())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        return DesktopPlace(displays: all, display: pointerDisplay)
    }

    private static var pointerDisplay: String? {
        guard let p = CGEvent(source: nil)?.location else { return nil }
        var id = CGDirectDisplayID(), n: UInt32 = 0
        guard CGGetDisplaysWithPoint(p, 1, &id, &n) == .success, n > 0,
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }
}
