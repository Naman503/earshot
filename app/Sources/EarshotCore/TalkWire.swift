import Foundation

/// The lines that go to and come from `claude -p` with stream-json both ways.
public enum TalkWire {
    public enum Event: Equatable, Sendable {
        /// `key`: where an API key came from ("none": the user's own Claude sign-in).
        case started(model: String, key: String)
        /// Who pays: the plan of the account signed in, or not (an API key, or nobody signed in).
        case account(onPlan: Bool)
        case text(String)
        /// The turn is over; `error`: what went wrong, if it did.
        case ended(error: String?)
        /// Past the plan's limits, on paid extra usage.
        case paidUsage
        case other
    }

    /// Spoken replies: no tools, so nothing a misheard sentence says can change anything.
    public static let instructions = """
        You are talking with the user on a voice call. Everything you write is read aloud by a voice.
        Start with the answer itself, and keep it to one to three short, plain sentences. No lists, headings, code, markdown, links or emoji.
        If a question needs more, give the short answer and offer to go on.
        The user's words come from speech recognition: allow for misheard words without remarking on them, and ask only if the meaning is really unclear.
        A line in square brackets at the start of a message comes from the app, not the user; don't mention it.
        On this call you can only talk. You can't open files, run commands or browse, so say so briefly if asked, and never claim to have done it.
        """

    public static func arguments(model: String = "sonnet") -> [String] {
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
         "--model", model, "--effort", "low", "--tools", "", "--permission-mode", "dontAsk", "--strict-mcp-config",
         "--disable-slash-commands", "--no-session-persistence", "--setting-sources", "", "--system-prompt", instructions]
    }

    /// The environment for `claude`: without API keys, which would be billed instead of
    /// the user's plan, and without another Claude session's own variables.
    public static func environment(_ env: [String: String], claude path: String) -> [String: String] {
        var env = env.filter { !$0.key.hasPrefix("ANTHROPIC_") && !$0.key.hasPrefix("CLAUDE") }
        env["PATH"] = "\((path as NSString).deletingLastPathComponent):/usr/bin:/bin:/opt/homebrew/bin"
        return env
    }

    /// Asked before anything is said: `claude` answers with the account it would use.
    public static let hello = line(["type": "control_request", "request_id": "hello", "request": ["subtype": "initialize"]])

    public static func user(_ text: String) -> Data {
        line(["type": "user", "message": ["role": "user", "content": text], "parent_tool_use_id": NSNull()])
    }

    /// Stops the reply being written; the turn then ends as usual. (What the Agent SDK's
    /// `interrupt()` sends; not in the command's own documentation, so don't rely on an answer.)
    public static func interrupt(_ id: String) -> Data {
        line(["type": "control_request", "request_id": id, "request": ["subtype": "interrupt"]])
    }

    private static func line(_ object: [String: Any]) -> Data {
        ((try? JSONSerialization.data(withJSONObject: object)) ?? Data()) + Data([0x0A])
    }

    public static func event(_ line: Data) -> Event {
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return .other }
        switch o["type"] as? String {
        case "system" where o["subtype"] as? String == "init":
            return .started(model: o["model"] as? String ?? "?", key: o["apiKeySource"] as? String ?? "?")
        case "control_response":
            guard let r = o["response"] as? [String: Any], r["request_id"] as? String == "hello" else { return .other }
            let account = (r["response"] as? [String: Any])?["account"] as? [String: Any]
            let plan = account?["subscriptionType"] as? String ?? "", key = account?["apiKeySource"] as? String ?? "none"
            return .account(onPlan: !plan.isEmpty && key == "none")
        case "stream_event":
            let delta = (o["event"] as? [String: Any])?["delta"] as? [String: Any]
            guard delta?["type"] as? String == "text_delta", let text = delta?["text"] as? String else { return .other }
            return .text(text)
        case "result":
            guard o["is_error"] as? Bool == true else { return .ended(error: nil) }
            return .ended(error: o["result"] as? String ?? o["subtype"] as? String ?? "error")
        case "rate_limit_event":
            return (o["rate_limit_info"] as? [String: Any])?["isUsingOverage"] as? Bool == true ? .paidUsage : .other
        default:
            return .other
        }
    }
}
