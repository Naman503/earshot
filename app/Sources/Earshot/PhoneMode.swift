import AppKit
import Darwin
import Foundation

/// Phone mode: while a phone is connected to this Mac through RustDesk, Earshot speaks
/// only into the BlackHole virtual device, which RustDesk sends to the phone. The Mac
/// itself stays silent, and RustDesk's audio capture doesn't count as a call.
enum PhoneMode {
    static let rustDeskBundle = "com.carriez.rustdesk"

    /// A RustDesk session is open: RustDesk runs its connection manager (`--cm`) only
    /// while someone is connected.
    static var remoteSessionActive: Bool {
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == rustDeskBundle }
            .contains { arguments(of: $0.processIdentifier).contains("--cm") }
    }

    /// The virtual device RustDesk captures and sends to the phone.
    static func phoneDevice(in devices: [OutputDevice]) -> OutputDevice? {
        devices.first { $0.name.localizedCaseInsensitiveContains("BlackHole") }
    }

    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }          // executable path
        while i < size, buf[i] == 0 { i += 1 }          // padding
        var args: [String] = []
        while i < size, args.count < argc {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }
}
