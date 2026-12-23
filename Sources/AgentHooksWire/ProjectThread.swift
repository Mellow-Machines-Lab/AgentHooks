import Foundation

/// The Claude project thread a session answers in: a project's thread that
/// runs on this Mac is an ordinary Claude app session, and only its prompts
/// say which thread they came from.
public enum ProjectThread {
    static let project = TerminalTab.Shape(prefix: "chan_", extra: "", max: 64)
    static let message = TerminalTab.Shape(prefix: "cmsg_", extra: "", max: 64)

    /// `chan_…/cmsg_…` from a prompt the project sent, or nil. Such a
    /// prompt is a `<wake>` that names the project, then the thread. A
    /// thread's first one names no thread: its message starts it. Only the
    /// tags before the message's own words are read.
    static func find(in prompt: String) -> String? {
        let text = prompt.drop { $0.isWhitespace }
        guard text.hasPrefix("<wake ") else { return nil }
        let tags = text.prefix(2000).split(separator: "<", maxSplits: 5).prefix(4).map { $0.prefix { $0 != ">" } }
        guard tags.count > 2, tags[1].hasPrefix("project "), value("type", in: tags[1]) == "project",
              let chan = value("id", in: tags[1]), project.matches(chan) else { return nil }
        let thread = tags[2].hasPrefix("thread ") ? value("ts", in: tags[2])
            : tags[2].hasPrefix("message ") ? value("id", in: tags[2]) : nil
        guard let thread, message.matches(thread) else { return nil }
        return chan + "/" + thread
    }

    /// The link that opens `id` (`chan_…/cmsg_…`) in the Claude app, when it
    /// has its shape.
    public static func link(_ id: String) -> String? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, project.matches(parts[0]), message.matches(parts[1]) else { return nil }
        return "claude://code/project/\(parts[0])?thread=\(parts[1])"
    }

    private static func value(_ name: String, in tag: Substring) -> String? {
        guard let start = tag.range(of: " \(name)=\"") else { return nil }
        return String(tag[start.upperBound...].prefix { $0 != "\"" })
    }
}
