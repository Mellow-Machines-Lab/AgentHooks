import Foundation
import Testing
@testable import AgentHooksWire

@Suite struct CodexInputWireTests {
    let call = "call_A9-b_c"
    let tool = "request_user_input_async"
    let yes = #"{"accepted":true}"#

    func extract(_ fields: [String: Any], agent: String = "codex", keepText: Bool = true) throws -> HookLine {
        let data = try JSONSerialization.data(withJSONObject: fields.merging(["session_id": "s"]) { a, _ in a })
        return try #require(HookLine.extract(agent: agent, payload: data, ts: 5, keepText: keepText))
    }

    func result(_ response: Any, _ extra: [String: Any] = [:]) throws -> HookLine {
        var fields: [String: Any] = ["hook_event_name": "PostToolUse", "tool_name": tool, "tool_use_id": call,
                                     "tool_input": ["question": "PRIVATE", "accepted": true], "tool_response": response]
        fields.merge(extra) { _, new in new }
        return try extract(fields)
    }

    @Test func onlyAConfirmedToolResultCarriesTheID() throws {
        let content = [["type": "text", "text": yes]]
        let responses: [Any] = [yes, ["accepted": true], ["output": ["accepted": true]],
                                ["type": "function_call_output", "output": yes], ["content": content],
                                ["output": [["type": "output_text", "text": yes]]]]
        for response in responses {
            let line = try result(response)
            #expect(line.inputAccepted == call)
            #expect(line.inputReply == nil)
            #expect(HookLine.decode(line.encoded()) == line)
            let wire = String(decoding: line.encoded(), as: UTF8.self)
            #expect(wire.contains(#""input_accepted":"call_A9-b_c""#))
            #expect(!wire.contains("PRIVATE"))
        }
    }

    @Test func errorsLookalikesAndUnrelatedEnvelopesNeverAsk() throws {
        let block = ["type": "text", "text": yes]
        let responses: [Any] = [true, "true", "text \(yes)", ["accepted": false], ["accepted": 1], ["accepted": "true"],
                                ["isError": true, "content": [block]], ["error": "failed", "accepted": true],
                                ["status": "failed", "output": yes], ["call_id": "call_other", "output": yes],
                                ["success": false, "output": yes], ["content": [block, block]],
                                ["other": ["accepted": true]], ["output": ["output": yes]]]
        for response in responses {
            let line = try result(response)
            #expect(line.inputAccepted == nil)
        }
        let overrides: [[String: Any]] = [
            ["hook_event_name": "PreToolUse"], ["hook_event_name": "PostToolUseFailure"],
            ["hook_event_name": "PermissionRequest"], ["tool_name": "mcp__other__" + tool],
            ["tool_name": "request_user_input"], ["tool_use_id": NSNull()], ["is_error": true]
        ]
        for extra in overrides {
            let line = try result(yes, extra)
            #expect(line.inputAccepted == nil)
        }
    }

    func item(_ id: String, index: Any = 0, answer: String = "PRIVATE_REPLY") throws -> [String: String] {
        let key = try JSONSerialization.data(withJSONObject: [tool, id, index] as [Any])
        return ["questionItemId": String(decoding: key, as: UTF8.self), "question": "PRIVATE_QUESTION", "answer": answer]
    }

    func prompt(_ items: [[String: String]]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: items)
        return "<send_user_message_question_reply>\n\(String(decoding: data, as: UTF8.self))\n</send_user_message_question_reply>"
    }

    @Test func allQuestionsShareAnIDAndNoWordsLeaveEvenForALongReply() throws {
        let text = try prompt([item(call), item(call, index: 1, answer: String(repeating: "私", count: HookLine.maxMessage + 1))])
        #expect(HookLine.codexReplyID(text) == call)
        let fields = ["hook_event_name": "UserPromptSubmit", "prompt": text]
        for keep in [false, true] {
            let line = try extract(fields, keepText: keep)
            #expect(line.inputReply == call)
            #expect(line.inputAccepted == nil)
            #expect(line.prompt == nil)
            #expect(HookLine.decode(line.encoded()) == line)
            let wire = String(decoding: line.encoded(), as: UTF8.self)
            #expect(wire.contains(#""input_reply":"call_A9-b_c""#))
            #expect(!wire.contains("PRIVATE"))
            #expect(!wire.contains("questionItemId"))
        }
    }

    @Test func damagedTaggedPromptsArePrivateAndCannotAnswer() throws {
        let ok = try prompt([item(call)])
        #expect(HookLine.codexReplyID(ok + "\n") == call)
        let damaged = try [prompt([]), prompt([item(call), item("call_another", index: 1)]),
                           prompt([item(call, index: -1)]), prompt([item(call, index: true)]),
                           prompt([item(call, index: "0")]), ok.replacingOccurrences(of: tool, with: "shell"),
                           ok.replacingOccurrences(of: "answer", with: "other"), ok + " extra",
                           " " + ok, "extra " + ok, String(ok.dropLast(20)), "<send_user_message_question_reply>\nPRIVATE"]
        for text in damaged {
            let line = try extract(["hook_event_name": "UserPromptSubmit", "prompt": text])
            #expect(line.inputReply == nil)
            #expect(line.prompt == nil)
            #expect(!String(decoding: line.encoded(), as: UTF8.self).contains("PRIVATE"))
        }
        let ordinary = "Explain <send_user_message_question_reply>."
        let regular = try extract(["hook_event_name": "UserPromptSubmit", "prompt": ordinary])
        #expect(regular.prompt == ordinary)
        #expect(regular.inputReply == nil)
        let claude = try extract(["hook_event_name": "UserPromptSubmit", "prompt": ok], agent: "claude")
        #expect(claude.inputReply == nil)
        #expect(claude.prompt == ok)
    }

    @Test func aLegacyClientCanOnlySupplyACompleteMatchingEnvelope() throws {
        let text = try prompt([item(call)])
        func old(_ prompt: String) throws -> HookLine {
            let data = try JSONSerialization.data(withJSONObject: ["agent": "codex", "hook": "UserPromptSubmit",
                                                                   "session": "s", "prompt": prompt])
            return try #require(HookLine.decode(data))
        }
        let valid = try old(text)
        #expect(valid.inputReply == call)
        #expect(valid.prompt == nil)
        let cut = try old(String(text.dropLast()))
        #expect(cut.inputReply == nil)
        #expect(cut.prompt == nil)
    }

    @Test func rejectUnsafeOrTruncatedIDsAndInvalidWireAssociations() throws {
        for id in ["call_", "not_a_call", "call_/path", "call_\n", "call_é", "call_" + String(repeating: "x", count: 300)] {
            let line = try result(yes, ["tool_use_id": id])
            #expect(line.inputAccepted == nil)
            #expect(line.toolUseID == nil)
            let text = try prompt([item(id)])
            #expect(HookLine.codexReplyID(text) == nil)
        }
        let forged = HookLine(agent: "codex", hook: "PermissionRequest", session: "s", tool: tool,
                              toolUseID: call, inputAccepted: call, inputReply: call, ts: 1)
        let decoded = try #require(HookLine.decode(forged.encoded()))
        #expect(decoded.inputAccepted == nil)
        #expect(decoded.inputReply == nil)
    }
}
