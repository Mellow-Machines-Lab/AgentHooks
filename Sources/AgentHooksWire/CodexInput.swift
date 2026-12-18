import Foundation

extension HookLine {
    static let codexQuestion = "request_user_input_async"
    private static let callShape = TerminalTab.Shape(prefix: "call_", extra: "_-", max: 128 - "call_".utf8.count)
    private static let replyTag = "send_user_message_question_reply"

    static func codexCallID(_ value: Any?) -> String? {
        guard let id = value as? String, callShape.matches(id) else { return nil }
        return id
    }

    // Discard even a damaged or truncated reply rather than treating the
    // person's answers as a prompt. An ordinary mention isn't a reply.
    static func taggedReply(_ prompt: String) -> Bool {
        prompt.drop(while: { $0.isWhitespace }).hasPrefix("<\(replyTag)") || prompt.contains("<\(replyTag)>\n")
    }

    /// A Codex question can have several answers, all to the same call.
    /// An old client may have sent the reply envelope as a prompt.
    public static func codexReplyID(_ prompt: String) -> String? {
        let start = "<\(replyTag)>\n", end = "\n</\(replyTag)>"
        // The Desktop envelope ends with a newline. Some clients strip it.
        let message = prompt.hasSuffix("\n") ? prompt.dropLast() : prompt[...]
        guard message.hasPrefix(start), message.hasSuffix(end) else { return nil }
        let body = message.dropFirst(start.count).dropLast(end.count)
        guard let items = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: Any]] else { return nil }
        var call: String?
        for item in items {
            guard item.count == 3, item["question"] is String, item["answer"] is String,
                  let key = item["questionItemId"] as? String,
                  let parts = try? JSONSerialization.jsonObject(with: Data(key.utf8)) as? [Any],
                  parts.count == 2 || parts.count == 3,
                  parts[0] as? String == codexQuestion, let id = codexCallID(parts[1]),
                  call == nil || call == id else { return nil }
            if parts.count == 3 {
                guard flag(parts[2]) == nil, let index = parts[2] as? Int, index >= 0 else { return nil }
            }
            call = id
        }
        return call
    }

    // JSONSerialization also bridges numeric 1 to Bool. Only a JSON
    // boolean counts as an acknowledgement.
    private static func flag(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func succeeded(_ fields: [String: Any]) -> Bool {
        if let error = fields["error"], !(error is NSNull) { return false }
        if let success = fields["success"], flag(success) != true { return false }
        if let status = fields["status"] as? String, ["failed", "error", "cancelled", "canceled"].contains(status) { return false }
        for key in ["isError", "is_error", "failed", "is_interrupt"] {
            if let value = fields[key], flag(value) != false { return false }
        }
        return true
    }

    /// Only the built-in tool's result, never its arguments. Recognize a
    /// direct result, its output wrapper or a single text content block.
    /// Never search arbitrary text or recursively descend into tool output.
    static func codexAccepted(_ payload: [String: Any]) -> Bool {
        func parsed(_ value: Any?) -> Any? {
            guard let text = value as? String else { return value }
            return try? JSONSerialization.jsonObject(with: Data(text.utf8))
        }
        guard succeeded(payload) else { return false }
        var value = parsed(payload["tool_response"])
        if let envelope = value as? [String: Any] {
            guard succeeded(envelope) else { return false }
            if let call = envelope["call_id"], codexCallID(call) != codexCallID(payload["tool_use_id"]) { return false }
            if let accepted = envelope["accepted"] { return flag(accepted) == true }
            if let output = envelope["output"] { value = parsed(output) }
        }
        if let envelope = value as? [String: Any], let content = envelope["content"] {
            guard succeeded(envelope), envelope["accepted"] == nil else { return false }
            value = content
        }
        if let parts = value as? [[String: Any]] {
            guard parts.count == 1, let type = parts[0]["type"] as? String, type == "text" || type == "output_text",
                  succeeded(parts[0]), let text = parts[0]["text"] as? String else { return false }
            value = parsed(text)
        }
        guard let result = value as? [String: Any], succeeded(result) else { return false }
        return flag(result["accepted"]) == true
    }

    /// Recheck the wire fields at the app boundary. Older clients may
    /// have kept a reply in the prompt field, possibly cut short.
    mutating func checkCodexInput(prompt original: String?) {
        guard agent == "codex" else {
            inputAccepted = nil
            inputReply = nil
            return
        }
        if tool == Self.codexQuestion { toolUseID = Self.codexCallID(toolUseID) }
        if hook != "PostToolUse" || tool != Self.codexQuestion || inputAccepted != toolUseID || interrupt || toolError != nil {
            inputAccepted = nil
        }
        if hook != "UserPromptSubmit" {
            inputReply = nil
        } else if let original {
            inputReply = Self.codexReplyID(original)
            if Self.taggedReply(original) { prompt = nil }
        } else {
            inputReply = Self.codexCallID(inputReply)
        }
    }
}
