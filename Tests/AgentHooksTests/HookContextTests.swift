import AgentHooksWire
import Foundation
import Testing

/// An app's few words for the agent at a session's start (`HookContext`):
/// Claude's `SessionStart` alone, the file's text alone, and nothing when
/// there's nothing to say.
@Suite struct HookContextTests {
    func payload(_ hook: String) -> Data { Data(#"{"hook_event_name":"\#(hook)","session_id":"s"}"#.utf8) }

    func file(_ text: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("context-\(UUID().uuidString).txt")
        try Data(text.utf8).write(to: url)
        return url.path
    }

    @Test func claudesSessionStartGetsTheFilesText() throws {
        let path = try file("  Boop shows what you do.\n")
        let out = try #require(HookContext.output(agent: "claude", payload: payload("SessionStart"), file: path))
        let json = try #require(try JSONSerialization.jsonObject(with: out) as? [String: Any])
        let inner = try #require(json["hookSpecificOutput"] as? [String: Any])
        #expect(inner["hookEventName"] as? String == "SessionStart")
        #expect(inner["additionalContext"] as? String == "Boop shows what you do.")
    }

    @Test func nothingElseGetsAnything() throws {
        let path = try file("Boop shows what you do.")
        #expect(HookContext.output(agent: "claude", payload: payload("PreToolUse"), file: path) == nil, "only a session's start")
        #expect(HookContext.output(agent: "codex", payload: payload("SessionStart"), file: path) == nil, "Claude's alone")
        #expect(HookContext.output(agent: "claude", payload: payload("SessionStart"), file: nil) == nil)
        #expect(HookContext.output(agent: "claude", payload: payload("SessionStart"), file: "/nowhere/context.txt") == nil)
        #expect(HookContext.output(agent: "claude", payload: payload("SessionStart"), file: try file(" \n")) == nil, "empty")
        let long = try file(String(repeating: "a", count: HookContext.maxBytes + 1))
        #expect(HookContext.output(agent: "claude", payload: payload("SessionStart"), file: long) == nil, "too long")
        #expect(HookContext.output(agent: "claude", payload: Data("not json".utf8), file: path) == nil)
    }

    @Test func theFileFollowsTheFlag() {
        #expect(HookContext.file(in: ["claude", "--keep-text", "--context", "/a b/c.txt"]) == "/a b/c.txt")
        #expect(HookContext.file(in: ["claude", "--context"]) == nil)
        #expect(HookContext.file(in: ["claude", "--keep-text"]) == nil)
    }
}
