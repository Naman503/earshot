import EarshotCore
import Foundation

/// The work session beside a voice conversation: a second Claude for one task at a time,
/// which can read files and search the web and nothing else. It runs only while a task does.
@MainActor
final class TalkWork {
    struct Task { let words: String, message: String }
    enum Event { case began(Task), step(String), finished(Task, reply: String), failed(Task, String), paidUsage }
    var onEvent: ((Event) -> Void)?

    private var claude: ClaudeProcess?
    private(set) var now: Task?
    private(set) var waiting: [Task] = []
    private var began = Date()

    /// A task still going after this long is given up.
    private static let longest: TimeInterval = 600
    private static let mostWaiting = 3

    /// false: too many wait already.
    func add(_ task: Task) -> Bool {
        guard now == nil else {
            guard waiting.count < Self.mostWaiting else { return false }
            waiting.append(task)
            Log.write("talk work: a task waits (\(waiting.count))")
            return true
        }
        run(task)
        return true
    }

    /// Everything, running or waiting. false: there was nothing.
    @discardableResult
    func stop() -> Bool {
        guard now != nil else { return false }
        waiting = []
        Log.write("talk work: stopped")
        leave()
        return true
    }

    private func leave() {
        claude?.stop(now: true)
        claude = nil
        now = nil
    }

    private func run(_ task: Task) {
        now = task
        began = Date()
        onEvent?(.began(task))
        let mine = began
        _Concurrency.Task {
            let folders = await Self.folders(), inside = await Self.inside(folders)
            guard now != nil, began == mine else { return }
            guard let c = ClaudeProcess("talk work", TalkTask.arguments(folders: folders, inside: inside), quality: .utility) else {
                done(.failed(task, "Claude couldn't be started"))
                return
            }
            claude = c
            Log.write("talk work: \(Log.quote(task.words, 120)), \(folders.count) folders")
            c.onEvent = { [weak self] e in
                switch e {
                case .step(let what): self?.onEvent?(.step(what))
                case .account: self?.claude?.write(TalkWire.user(task.message))
                case .ended(let error, let reply):
                    guard let self else { return }
                    Log.write("talk work: \(error == nil ? "finished" : "failed") after \(Int(Date().timeIntervalSince(self.began))) s, \(reply.count) chars")
                    self.done(error.map { .failed(task, $0) } ?? .finished(task, reply: reply))
                default: break
                }
            }
            c.onExit = { [weak self] _ in self?.done(.failed(task, "it stopped working")) }
            c.onUnpaid = { [weak self] in
                self?.stop()
                self?.onEvent?(.paidUsage)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longest) { [weak self] in
            guard let self, self.now != nil, self.began == mine else { return }
            Log.write("talk work: took too long")
            self.done(.failed(task, "it took too long"))
        }
    }

    private func done(_ event: Event) {
        leave()
        onEvent?(event)
        // (The answer may have ended the conversation.)
        if now == nil, !waiting.isEmpty { run(waiting.removeFirst()) }
    }

    /// The names of the folders in each, so a project needn't be searched for.
    private nonisolated static func inside(_ folders: [String]) async -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: folders.map { f in
            let all = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: f), includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            let names = all.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }.map(\.lastPathComponent)
            return (f, Array(names.sorted().prefix(80)))
        })
    }

    /// The folders Claude Code was used in lately, newest first: the user's own projects.
    private nonisolated static func folders() async -> [String] {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        func changed(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        func list(_ u: URL) -> [URL] { (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
        let since = Date().addingTimeInterval(-90 * 86400)
        let projects = list(home.appendingPathComponent(".claude/projects")).map { ($0, changed($0)) }.filter { $0.1 > since }.sorted { $0.1 > $1.1 }
        let used = projects.prefix(60).compactMap { project, _ -> String? in
            // Every line of a transcript names its folder, but the first ones can be too long to be whole here.
            for transcript in list(project).filter({ $0.pathExtension == "jsonl" }).sorted(by: { changed($0) > changed($1) }).prefix(5) {
                guard let file = try? FileHandle(forReadingFrom: transcript) else { continue }
                defer { try? file.close() }
                for line in String(decoding: (try? file.read(upToCount: 65536)) ?? Data(), as: UTF8.self).split(separator: "\n") {
                    if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let cwd = o["cwd"] as? String { return cwd }
                }
            }
            return nil
        }
        // (By name only: asking the disk about a closed folder would already make macOS ask.)
        return TalkTask.folders(used, home: home.path).filter { fm.fileExists(atPath: $0) }
    }
}
