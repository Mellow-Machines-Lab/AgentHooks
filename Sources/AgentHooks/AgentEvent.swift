import Foundation

/// The agents agent-hooks listens to, by the name `agent-hook` is called
/// with.
public enum Agent: String, CaseIterable, Codable, Sendable {
    case claude, codex

    /// `Claude Code`, `Codex`.
    public var displayName: String { self == .claude ? "Claude Code" : "Codex" }
}

/// One thing an agent did, whichever agent it was: a hook
/// mapped to a kind of thing (`session`, `turn`, `tool`, `subagent`) and
/// where in its life it is (`start`, `wait`, `end`), with the few facts
/// that hook carries. Everything agent-specific stays in `Mapping`.
public struct AgentEvent: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case session, turn, tool, subagent }
    /// Only a `tool` waits: on you, for permission or an answer.
    public enum Phase: String, Codable, Sendable { case start, wait, end }
    /// How a turn ended.
    public enum Outcome: String, Codable, Sendable { case done, failed, stopped }
    /// What a waiting tool call asks you for.
    public enum Asking: String, Codable, Sendable { case permission, input }

    public var agent: Agent
    public var kind: Kind
    public var phase: Phase
    /// The agent's own name for the hook: `PreToolUse`, `Interrupt`.
    public var hook: String
    /// The agent's session: `session_id`, or Codex's thread.
    public var session: String
    /// When it happened, in unix milliseconds.
    public var at: Int64
    /// The Claude subagent it came from (`agent_id`); nil for the main agent.
    public var subagent: String?
    /// What kind of Claude subagent (`agent_type`): `Explore`, `Plan`.
    public var subagentType: String?
    public var cwd: String?

    // On any hook that has them.
    /// The thread's name as its agent's app shows it (`ThreadName`).
    public var name: String?
    /// The app the agent runs in, by bundle ID (`HostApp`).
    public var app: String?
    /// The Claude app's own ID for the session: `local_…`, or by Remote
    /// Control the remote session's `session_…`.
    public var appSession: String?
    /// The Claude project thread it answers in, `chan_…/cmsg_…`, on a
    /// prompt from one.
    public var appThread: String?
    /// Where in a terminal the agent runs (`TerminalTab`): its tab.
    public var terminal: TerminalTab?
    /// The agent's permission mode: Claude's `default`, `plan`, `acceptEdits`…
    public var mode: String?
    /// The agent's process (`AgentProcess`), so a session can be told
    /// apart from one whose agent is gone.
    public var process: AgentProcess?

    // By kind and phase.
    /// A session start's source: `startup`, `resume`, `clear` or `compact`
    /// (its context was compacted, and the work goes on).
    public var source: String?
    /// A turn start's prompt, with `--keep-text`.
    public var prompt: String?
    public var tool: String?
    /// What kind of work the tool call is, from `tool` (`ToolKind`).
    public var toolKind: ToolKind? { tool.map(ToolKind.of) }
    public var toolUseID: String?
    /// What a tool call is about: `tests`, `build`, `deploy`, `docs` or
    /// `inspect` (`Topic`).
    public var topic: String?
    /// A shell call's program, as a word from a closed list (`Program`):
    /// `grep`, `git log`, `run`. Never its arguments, but with
    /// `--keep-text` any program's name and subcommand (`make test`).
    public var program: String?
    /// A tool call's glimpse, with `--keep-text`: up to three short pieces
    /// of what it touched (`Glimpse`), a space between each.
    public var glimpse: String?
    /// An edit's file type, its first file's extension (`swift`).
    public var fileType: String?
    /// On the call that sends a helper: its job, in its agent's few words,
    /// with `--keep-text`; and on its end, the helper's `agent_id` when the
    /// result says it, which a `SubagentStart` then has as its `subagent`.
    public var job: String?
    public var helper: String?
    /// An edit tool call's lines added and removed (`EditSize`): on a start,
    /// what it will change if it goes ahead; on an end, what it changed.
    /// Only counts, never the text.
    public var linesAdded: Int?
    public var linesRemoved: Int?
    /// Whether a tool call failed. Only Claude says; nil from Codex.
    public var failed: Bool?
    /// A failed call's or turn's error, as a short class.
    public var error: String?
    /// A wait's request: permission or input.
    public var asking: Asking?
    /// A caller verified that this request reached a person. Codex's
    /// pre-routing `PermissionRequest` hook cannot establish this, so the
    /// hook client leaves it nil. Only a verified attention source sets it.
    public var requiresUserInput: Bool?
    /// The call ID of a structured Codex answer. A reply is not a new turn.
    public var inputReply: String?
    /// The Claude `Notification` type a wait or a stop came as, which
    /// repeats a request its own hook makes.
    public var notice: String?
    /// A turn end's outcome.
    public var outcome: Outcome?
    /// A done turn's last message, with `--keep-text`.
    public var message: String?
    /// On a `tool` end, a task the agent created or updated: its ID, and
    /// its status (`pending`, `in_progress`, `completed` or `deleted`).
    public var todoID: String?
    public var todoStatus: String?
    /// On a `tool` start, the agent's whole to-do list: how many items are
    /// completed, of how many.
    public var todosDone: Int?
    public var todosTotal: Int?

    public init(agent: Agent, kind: Kind, phase: Phase, hook: String, session: String, at: Int64,
                subagent: String? = nil, subagentType: String? = nil, cwd: String? = nil, name: String? = nil,
                app: String? = nil, appSession: String? = nil, appThread: String? = nil, terminal: TerminalTab? = nil, mode: String? = nil,
                source: String? = nil, prompt: String? = nil, tool: String? = nil, toolUseID: String? = nil,
                topic: String? = nil, linesAdded: Int? = nil, linesRemoved: Int? = nil, failed: Bool? = nil, error: String? = nil, asking: Asking? = nil, notice: String? = nil,
                outcome: Outcome? = nil, message: String? = nil, process: AgentProcess? = nil, todoID: String? = nil,
                todoStatus: String? = nil, todosDone: Int? = nil, todosTotal: Int? = nil,
                requiresUserInput: Bool? = nil) {
        self.agent = agent
        self.kind = kind
        self.phase = phase
        self.hook = hook
        self.session = session
        self.at = at
        self.subagent = subagent
        self.subagentType = subagentType
        self.cwd = cwd
        self.name = name
        self.app = app
        self.appSession = appSession
        self.appThread = appThread
        self.terminal = terminal
        self.mode = mode
        self.source = source
        self.prompt = prompt
        self.tool = tool
        self.toolUseID = toolUseID
        self.topic = topic
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.failed = failed
        self.error = error
        self.asking = asking
        self.requiresUserInput = requiresUserInput
        self.notice = notice
        self.outcome = outcome
        self.message = message
        self.process = process
        self.todoID = todoID
        self.todoStatus = todoStatus
        self.todosDone = todosDone
        self.todosTotal = todosTotal
    }

    /// Its JSON keys, snake_case both ways, so an event an app wrote reads
    /// back as it was.
    enum CodingKeys: String, CodingKey {
        case inputReply = "input_reply"
        case agent, kind, phase, hook, session, at, subagent, cwd, name, app, terminal, mode, source, prompt, tool, topic,
             program, glimpse, job, helper, failed, error, asking, notice, outcome, message, process
        case fileType = "file_type", subagentType = "subagent_type", appSession = "app_session", appThread = "app_thread", toolUseID = "tool_use_id",
             linesAdded = "lines_added", linesRemoved = "lines_removed", todoID = "todo_id", todoStatus = "todo_status",
             todosDone = "todos_done", todosTotal = "todos_total", requiresUserInput = "requires_user_input"
    }

    /// The session's key across agents: `claude/s1`.
    public var key: String { SessionFold.key(agent, session) }

    /// The event as one JSON line, keys sorted, for `agent-hooks tail`.
    public var jsonLine: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
    }
}
