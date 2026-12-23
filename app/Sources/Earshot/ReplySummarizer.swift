import EarshotCore
import Foundation

/// Spoken summaries of Claude replies, written by Claude Haiku through the
/// `claude` command on this Mac (your own Claude plan; no API key). The run is
/// stripped down — no tools, hooks, MCP servers or saved session — so it costs
/// about 1.5k tokens and never shows up as a session of its own.
/// Falls back to Apple's on-device model when `claude` isn't there or fails.
@MainActor
final class ReplySummarizer {
    struct Result {
        let text: String
        let by: String
    }

    private var cache: [String: Result] = [:]
    private var order: [String] = []

    /// The whole reply the tapped text is part of, from the session transcripts.
    nonisolated static func findReply(containing snippet: String) async -> ReplySummary.Reply? {
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
            let keys: [URLResourceKey] = [.contentModificationDateKey]
            let cutoff = Date().addingTimeInterval(-48 * 3600)
            var files: [(URL, Date)] = []
            for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] where f.pathExtension == "jsonl" {
                    if let m = try? f.resourceValues(forKeys: Set(keys)).contentModificationDate, m > cutoff { files.append((f, m)) }
                }
            }
            let sorted = files.sorted(by: { $0.1 > $1.1 }).map(\.0)
            // Plain words from the tapped text, as they're written in the raw file:
            // files without them are skipped unread.
            let needles = ReplySummary.searchKeys(snippet).map { Data($0.utf8) }
            // Recent replies: the end of each file, parsed.
            for file in sorted {
                guard let h = try? FileHandle(forReadingFrom: file) else { continue }
                defer { try? h.close() }
                guard let end = try? h.seekToEnd() else { continue }
                let start = end > 2_000_000 ? end - 2_000_000 : 0
                try? h.seek(toOffset: start)
                guard let data = try? h.readToEnd() else { continue }
                if !needles.isEmpty, !needles.contains(where: { data.range(of: $0) != nil }) { continue }
                let replies = ReplySummary.replies(inTail: String(decoding: data, as: UTF8.self), partial: start > 0)
                if let hit = ReplySummary.reply(containing: snippet, in: replies) { return hit }
            }
            // An older reply further up: find its words in the raw file (fast,
            // no parsing), then read just the part around them.
            for file in sorted {
                guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { continue }
                for needle in needles {
                    var upper = data.endIndex
                    for _ in 0..<3 {
                        guard let r = data.range(of: needle, options: .backwards, in: data.startIndex..<upper) else { break }
                        let lo = max(data.startIndex, r.lowerBound - 1_500_000), hi = min(data.endIndex, r.upperBound + 1_500_000)
                        let replies = ReplySummary.replies(inTail: String(decoding: data[lo..<hi], as: UTF8.self), partial: lo > data.startIndex)
                        if let hit = ReplySummary.reply(containing: snippet, in: replies) { return hit }
                        upper = r.lowerBound
                    }
                }
            }
            return nil
        }.value
    }

    func cached(_ id: String) -> Result? { cache[id] }

    /// A checked summary of `reply`, or nil (then read the reply in full).
    func summarize(_ reply: ReplySummary.Reply) async -> Result? {
        if let hit = cache[reply.id] { return hit }
        let source = reply.text
        let started = Date()
        var result: Result?
        if let text = await Self.viaClaude(source) {
            let bad = ReplySummary.unsupportedFacts(in: text, source: source)
            if bad.isEmpty { result = Result(text: text, by: "Haiku") }
            else { Log.write("reply summary: Haiku said \(Log.quote(bad.prefix(5).joined(separator: ", "))) that the reply doesn't; not using it") }
        }
        if result == nil, Summarizer.available,
           let text = await Summarizer.summarizePage(SessionTranscript.speakable(source), progress: { _, _ in }) {
            let bad = ReplySummary.unsupportedFacts(in: text, source: source)
            if bad.isEmpty { result = Result(text: text, by: "on-device model") }
            else { Log.write("reply summary: the on-device model said \(Log.quote(bad.prefix(5).joined(separator: ", "))) that the reply doesn't; not using it") }
        }
        Log.write("reply summary: \(result.map { "\($0.text.count) chars by \($0.by)" } ?? "none") for \(source.count) chars in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        if let result {
            cache[reply.id] = result
            order.append(reply.id)
            if order.count > 40 { cache[order.removeFirst()] = nil }
        }
        return result
    }

    nonisolated static var claudePath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func viaClaude(_ source: String) async -> String? {
        guard let path = claudePath else { Log.write("reply summary: no claude command found"); return nil }
        return await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = ["-p", "--model", "haiku", "--effort", "low", "--tools", "", "--strict-mcp-config",
                               "--no-session-persistence", "--disable-slash-commands", "--setting-sources", "",
                               "--output-format", "json", "--system-prompt", ReplySummary.instructions]
                // Run outside any project, so no project settings or CLAUDE.md load.
                p.currentDirectoryURL = FileManager.default.temporaryDirectory
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "\(URL(fileURLWithPath: path).deletingLastPathComponent().path):/usr/bin:/bin:/opt/homebrew/bin"
                p.environment = env
                let input = Pipe(), output = Pipe()
                p.standardInput = input
                p.standardOutput = output
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch {
                    Log.write("reply summary: couldn't start claude: \(error.localizedDescription)")
                    done.resume(returning: nil)
                    return
                }
                // Give up after 30 s.
                let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timer)
                input.fileHandleForWriting.write(Data("The reply to summarize:\n\n\(source)".utf8))
                try? input.fileHandleForWriting.close()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    Log.write("reply summary: claude gave no answer (exit \(p.terminationStatus))")
                    done.resume(returning: nil)
                    return
                }
                let text = (obj["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if obj["is_error"] as? Bool == true || text.isEmpty {
                    Log.write("reply summary: claude error (exit \(p.terminationStatus)): \(Log.quote(text, 120))")
                    done.resume(returning: nil)
                    return
                }
                if let usage = obj["usage"] as? [String: Any] {
                    let tin = (usage["input_tokens"] as? Int ?? 0) + (usage["cache_read_input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0)
                    Log.write("reply summary: Haiku used \(tin) in, \(usage["output_tokens"] as? Int ?? 0) out")
                }
                done.resume(returning: TextPrep.dropPreamble(text))
            }
        }
    }
}
