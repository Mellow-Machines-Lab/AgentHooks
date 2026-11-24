import Foundation

/// A few words an app gives the agent at the start of each of its sessions,
/// from a file the app keeps (`agent-hook claude --context FILE`): Claude
/// Code adds a `SessionStart` hook's `additionalContext` to what the agent
/// reads. Only Claude's, only at a session's start, only the file's text,
/// and nothing when the file is missing, empty or too long. It answers
/// nothing for the agent: it never approves, blocks or changes a call.
public enum HookContext {
    /// The most text that's passed on, in bytes.
    public static let maxBytes = 2048

    /// What the hook prints for `payload`: the context for Claude's
    /// `SessionStart`, else nil.
    public static func output(agent: String, payload: Data, file: String?) -> Data? {
        guard agent == "claude", let file,
              let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              json["hook_event_name"] as? String == "SessionStart",
              let data = FileManager.default.contents(atPath: file), data.count <= maxBytes,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let object: [String: Any] = ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": text]]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// The file named after `--context` among a hook's arguments.
    public static func file(in arguments: [String]) -> String? {
        guard let at = arguments.firstIndex(of: "--context"), at + 1 < arguments.count else { return nil }
        return arguments[at + 1]
    }
}
