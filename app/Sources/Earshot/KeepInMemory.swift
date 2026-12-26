import Darwin
import Foundation

/// Keeps Earshot's own memory in RAM (about 70 MB). When the Mac ran short,
/// macOS moved nearly all of it to disk between readings, and a tap then
/// froze the app for seconds while it came back.
/// (The voice does the same for itself: `Memory` in engine/server.py.)
enum KeepInMemory {
    private static let limit = 128 << 20
    private static let queue = DispatchQueue(label: "earshot.keep-in-memory", qos: .utility)
    nonisolated(unsafe) private static var held = 0  // on `queue`

    static func hold() { queue.async { pin() } }

    /// Pins the heap's pages that are in use. Those already pinned cost nothing more.
    private static func pin() {
        let page = Int(vm_page_size)
        var address: mach_vm_address_t = 0
        var depth: natural_t = 0
        var total = 0
        while total < limit {
            var size: mach_vm_size_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard ok == KERN_SUCCESS else { break }
            if info.is_submap != 0 { depth += 1; continue }
            // The heap: malloc's own regions, readable and writable.
            if info.protection == VM_PROT_READ | VM_PROT_WRITE, [1, 2, 3, 4, 6, 7, 8, 9, 11, 12].contains(info.user_tag),
               let base = UnsafeMutableRawPointer(bitPattern: UInt(address)) {
                var pages = [CChar](repeating: 0, count: Int(size) / page)
                if mincore(base, Int(size), &pages) == 0 {
                    // In RAM, on disk or written to; pinning untouched pages would only fill memory.
                    let used = CChar(MINCORE_INCORE | pagedOutOrCopied)
                    var i = 0
                    while i < pages.count, total < limit {
                        guard pages[i] & used != 0 else { i += 1; continue }
                        var j = i
                        while j < pages.count, pages[j] & used != 0 { j += 1 }
                        if mlock(base + i * page, (j - i) * page) == 0 { total += (j - i) * page }
                        i = j
                    }
                }
            }
            address += size
        }
        if abs(total - held) > 16 << 20 { Log.write("memory: keeping \(total >> 20) MB of the app in RAM") }
        held = total
    }

    /// `MINCORE_PAGED_OUT` (0x20) and `MINCORE_COPIED` (0x40), as in <sys/mman.h>.
    private static let pagedOutOrCopied: Int32 = 0x60
}
