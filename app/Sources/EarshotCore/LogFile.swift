import Foundation

/// A log that never grows without end: once the file passes `limit`, it becomes
/// `<name>.old.log` (replacing the previous one) and a fresh file is started.
/// Not thread-safe: use it from one queue.
public final class LogFile {
    public let url: URL
    private let limit: Int
    private var handle: FileHandle?
    private var size = 0
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public init(url: URL, limit: Int = 2_000_000) {
        self.url = url
        self.limit = limit
    }

    deinit { try? handle?.close() }

    /// Where the log goes when it's full.
    public var oldURL: URL { url.deletingPathExtension().appendingPathExtension("old.log") }

    public func append(_ message: String, at date: Date = Date()) {
        let data = Data("\(stamp.string(from: date)) \(message)\n".utf8)
        if !isCurrent { open() }
        if size > 0, size + data.count > limit { rotate() }
        try? handle?.write(contentsOf: data)
        size += data.count
    }

    /// The open handle still leads to the file at `url`. The folder can be
    /// cleaned away while the app runs, and a test copy can rotate the file:
    /// without this check, every later line would go to a file nobody sees.
    private var isCurrent: Bool {
        guard let handle else { return false }
        var ours = stat(), there = stat()
        guard fstat(handle.fileDescriptor, &ours) == 0, stat(url.path, &there) == 0 else { return false }
        size = Int(there.st_size)  // another copy may have written too
        return ours.st_ino == there.st_ino && ours.st_dev == there.st_dev
    }

    private func open() {
        try? handle?.close()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // O_APPEND: two copies of the app can write without overwriting each other.
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        handle = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate() {
        // Rename replaces the old log in one step.
        guard rename(url.path, oldURL.path) == 0 else { return }
        open()
    }
}
