import Foundation

/// Every agent session and what it's doing: working, idle or
/// waiting on you ("needs you"), with its running tool calls, from the
/// events `Mapping` makes. The rules are the fiddly part of agent-hooks:
/// Codex's early request and its grace, a `Notification` that repeats a
/// request its own hook makes, subagents asking alongside their parent,
/// hooks that land after their session ended, a session that's gone with
/// no `SessionEnd` (its process ended, it was archived in its app, a newer
/// thread took its process), and the safety net.
///
/// It's a pure state machine with no queue or clock of its own: `handle`
/// takes each event at its time, and `advance` runs the timers, about once
/// a second. Touch it from one queue.
public final class SessionTracker {
    /// A tool call running.
    public struct Call: Equatable, Sendable {
        /// Its key: the `tool_use_id`, or `#N` for one without.
        public let key: String
        public let tool: String
        /// What kind of work it is, from `tool` (`ToolKind`).
        public var kind: ToolKind { ToolKind.of(tool) }
        public let topic: String?
        /// `""` for the main agent, else the subagent's `agent_id`.
        public let by: String
        /// The order calls started in, for a result that names no call.
        public let order: Int
        public let startedAt: Int64
        /// A subagent started while it ran: for an `Agent` or `Task` call,
        /// that subagent's `SubagentStop` is its return, not this call's
        /// end.
        public internal(set) var sawSubagent = false
    }

    /// An agent's to-do list, as counts.
    public struct Todos: Equatable, Sendable {
        public let done: Int
        public let total: Int

        public init(done: Int, total: Int) {
            self.done = done
            self.total = total
        }
    }

    // Codex can ask a question while an independently verified permission
    // is pending. Only one is shown per session. Questions share a single
    // wait until the last matching reply, permissions belong to their calls.
    struct CodexWait: Sendable {
        enum Kind: Equatable, Sendable { case questions, permission(String?) }
        let kind: Kind
        let tool: String
        let asking: AgentEvent.Asking?
        let at: Int64
        let ref: Int?
        var due: Int64 { kind == .questions ? at : at + SessionTracker.codexGraceMs }
    }

    /// One session.
    public struct Session: Sendable {
        public let agent: Agent
        public let id: String
        /// Its project and workspace (`Place`): where its events come from,
        /// except while a request waits.
        public internal(set) var project: String
        public internal(set) var workspace: String?
        /// The thread's name as its agent's app shows it, the last an event
        /// brought.
        public internal(set) var name: String?
        /// The app the agent runs in and that app's ID for the session, the
        /// last an event brought: where the thread opens (`ThreadLink`).
        public internal(set) var app: String?
        public internal(set) var appSession: String?
        /// The Claude project thread its last prompt from one named.
        public internal(set) var appThread: String?
        /// Where in a terminal it runs, the last an event brought.
        public internal(set) var terminal: TerminalTab?
        /// The permission mode the last event that had one said.
        public internal(set) var mode: String?
        /// The agent's process, the last an event brought: while it runs, a
        /// request waits however long it's silent, up to a day; when it
        /// ends, so does the session, or for a thread that outlives its
        /// process (`Lifetime`) the request clears and the work stops, and
        /// it stays, idle. Nil from an older hook client.
        public internal(set) var process: AgentProcess?
        /// The agent's to-do list, as its last word on it said; nil before
        /// any, once it's empty, or once a prompt finds it all done. It
        /// lasts from turn to turn, as the agent's list does.
        public internal(set) var todos: Todos?
        /// Working on a turn: not idle, and not waiting on "needs you". A
        /// Codex request in its grace still counts as working.
        public internal(set) var working = false
        public internal(set) var turn = Turn()
        public internal(set) var lastEventAt: Int64
        /// When it last started, or a prompt did: in a process that runs
        /// one thread at a time, the latest to start is the one it runs.
        public internal(set) var begunAt: Int64?
        /// When "needs you" started showing.
        public internal(set) var needsSince: Int64?
        /// The number of the request it shows, in the order requests
        /// started showing, from `firstRequest` on: a new one when another
        /// asker's prompt shows in its place.
        public internal(set) var request = 0
        /// The `ref` of the event that made it show.
        public internal(set) var requestRef: Int?
        /// Codex: when "needs you" arrived, during the grace period.
        public internal(set) var pendingSince: Int64?
        /// Who is asking, while "needs you" waits: `""` for the main agent,
        /// a Claude subagent's id, or `"*"` for a `Notification` whose
        /// request's own hook hasn't come; each with
        /// the tool it asks for, or `""` for none.
        public internal(set) var askers: [String: String] = [:]
        /// What the request asks for, as its first asker said.
        public internal(set) var asking: AgentEvent.Asking?
        /// Open asynchronous questions belong to this session and turn.
        /// Ordinary tools continue running while the person considers them.
        public internal(set) var inputRequests: Set<String> = []
        var codexWaits: [CodexWait] = []
        var codexFront: CodexWait.Kind?
        // Claude: the matching call, when its hook supplied an ID.
        var askerCalls: [String: String] = [:]
        /// The tool calls running this turn, by key.
        public internal(set) var calls: [String: Call] = [:]
        /// The subagents seen starting this turn (`SubagentStart`) that
        /// haven't ended, by `agent_id`.
        public internal(set) var helpers: Set<String> = []
        /// The order sessions were first seen in.
        public let order: Int

        /// When "needs you" last cleared, to drop its late `Notification`.
        var clearedAt: Int64?
        /// A tool call has started since then: a new request follows one.
        var calledSinceClear = false
        /// The `Notification` types the waiting request's askers send, and
        /// those of the request that last cleared: only a late one of those
        /// is a copy.
        var notices: Set<String> = []
        var clearedNotices: Set<String> = []
        /// The tasks on its list: each one's status, by ID.
        var tasks: [String: String] = [:]

        init(agent: Agent, id: String, project: String, lastEventAt: Int64, order: Int) {
            self.agent = agent
            self.id = id
            self.project = project
            self.lastEventAt = lastEventAt
            self.order = order
        }

        public var key: String { SessionFold.key(agent, id) }
        /// Claude's plan mode.
        public var planMode: Bool { mode == "plan" }
        /// Where the thread opens.
        public var thread: ThreadRef {
            ThreadRef(agent: agent.rawValue, session: id, app: app, appSession: appSession, appThread: appThread,
                      terminal: terminal)
        }
        /// How long it lasts when no `SessionEnd` comes, by where it runs.
        public var lifetime: Lifetime { Lifetime.of(thread) }
    }

    /// Why a session ended with no `SessionEnd` (`sessionGone`).
    public enum Gone: String, Equatable, Sendable {
        /// Its agent's process ended (its terminal closed, it crashed, or
        /// by Remote Control it was archived on claude.ai), or, for a
        /// thread that outlives its process, that and its app keeps no
        /// record of it.
        case process
        /// It was archived in its agent's app (`ThreadArchive`).
        case archived
        /// A newer thread started in its agent's process, which runs one at
        /// a time (`/clear`, or `/resume` of another, without its end).
        case replaced
    }

    /// What an event did to its session, for an app that reacts to it.
    public enum Change: Equatable, Sendable {
        /// A session started, from its `source`: `startup`, `resume`…
        case sessionStarted(source: String?)
        case turnStarted
        case callStarted(Call)
        /// A call's result: the call it ended, if one was running, and
        /// whether it landed late, after its turn ended or stopped.
        case callEnded(Call?, late: Bool)
        /// A turn's end, and whether it ended one that was open.
        case turnEnded(AgentEvent.Outcome, endedTurn: Bool)
        /// A request: it started, joined the one waiting, or was a late copy.
        case asked
        case subagentStarted
        /// A subagent ended; `returned` when it's a helper seen starting,
        /// back while its turn goes on.
        case subagentEnded(returned: Bool)
        case sessionEnded
        /// A request nobody answered stopped showing: its session was
        /// silent for 10 minutes and has no process to check (the safety
        /// net). Only `advance` says it.
        case requestExpired
        /// A thread that outlives its agent's process (`Lifetime`, the
        /// Claude app's) lost its process while it waited or worked: its
        /// request cleared and its turn stopped. The session stays, idle,
        /// and is forgotten like any other. Only `advance` says it.
        case agentGone
        /// The session ended with no `SessionEnd`, and why: it's gone, as
        /// if its `SessionEnd` had come, until it starts again or you send
        /// it a prompt. Only `advance` says it.
        case sessionGone(Gone)
        /// Anything else that counted: a question answered, or a
        /// subagent's own turn-level hook.
        case other
    }

    /// The asker of a request that came as a `Notification` alone, which
    /// doesn't say who asked: any event from the session answers it.
    static let anyone = "*"
    /// How far apart a request's own hook and its `Notification` may land,
    /// either way round.
    static let noticeLagMs: Int64 = 5000
    /// A verified Codex request's grace period before "needs you" shows.
    /// Time alone never verifies its pre-routing permission hook.
    public static let codexGraceMs: Int64 = 2000
    /// In its first second, a request from "anyone" isn't answered by a
    /// call: its own hook may still be coming, and nobody answers a prompt
    /// that fast.
    public static let noticeFirstMs: Int64 = 1000
    /// The largest request number, so it fits in 32 bits.
    public static let maxRequest = Int(Int32.max)
    /// How often, at most, `advance` checks that silent sessions are still
    /// there (their agents' processes, their threads in their apps), and
    /// how long a session is silent before it's checked.
    public static let liveCheckMs: Int64 = 5000

    public private(set) var sessions: [String: Session] = [:]
    var fold = SessionFold()
    public private(set) var lastRequest: Int
    var callOrder = 0
    /// When `advance` last checked the sessions are there.
    var lastLiveCheck: Int64?
    let place: (String) -> Place
    let isRunning: (AgentProcess) -> Bool
    let archive: (ThreadRef) -> ThreadArchive.State

    /// `firstRequest` is where request numbers start: the first request
    /// shown gets the one after it. `place` names a working directory's
    /// project (`Places` caches it). `isRunning` says whether an agent's
    /// process still runs, and `archive` whether a thread was archived in
    /// its app. A tracker that folds only a log it reads back says every
    /// process runs and every thread is open.
    public init(firstRequest: Int = 0, place: @escaping (String) -> Place = { Place.at(cwd: $0) },
                isRunning: @escaping (AgentProcess) -> Bool = AgentProcess.isRunning,
                archive: @escaping (ThreadRef) -> ThreadArchive.State = { ThreadArchive.state($0) }) {
        lastRequest = firstRequest
        self.place = place
        self.isRunning = isRunning
        self.archive = archive
    }

    // MARK: - Inputs

    /// An agent's event at its time, the timers due by then run first:
    /// what it did, or nil when it didn't count (a hook that landed after
    /// its session ended, a stale idle notice). `ref` is the caller's own
    /// for it, such as a log's sequence number: a request keeps it.
    /// To hear what those timers did, call `advance(to: event.at,
    /// sparing: event.key)` first: then nothing is due any more.
    @discardableResult
    public func handle(_ event: AgentEvent, ref: Int? = nil) -> Change? {
        let now = event.at
        let key = event.key
        // The event's own session is left until after the event: a Codex
        // request past its grace that the event answers was never shown.
        advance(to: now, sparing: key)
        let change = apply(event, SessionFold.step(event), key, now, ref)
        if var s = sessions[key] {
            promote(&s, now)
            sessions[key] = s
        }
        return change
    }

    /// Runs every timer due by `now`: a Codex request past its grace shows;
    /// every 5 s, each session silent that long that's gone ends
    /// (`gone`), and a thread that outlives its process, waiting or
    /// working when the process ended, stops: its request clears and its
    /// turn ends; a session with no process to check that's silent 10
    /// minutes stops waiting and working; and a session silent a day is
    /// forgotten, whatever it does, so the table is what a day of events
    /// rebuilds. A process, or a thread in its app, is checked as it is
    /// when this runs, whatever `now` says.
    /// `sparing` is left to its event, which comes next: its Codex request
    /// isn't shown, nor it checked. Returns what the timers did that the
    /// table can't show, by session key: each request that expired, each
    /// session that ended and why, and each that stopped as its agent went.
    @discardableResult
    public func advance(to now: Int64, sparing: String? = nil) -> [String: Change] {
        var changes: [String: Change] = [:]
        if lastLiveCheck.map({ now - $0 >= Self.liveCheckMs }) ?? true {
            lastLiveCheck = now
            for (key, var s) in sessions.sorted(by: { $0.value.order < $1.value.order })
            where key != sparing && now - s.lastEventAt >= Self.liveCheckMs {
                let ended = s.process.map { !isRunning($0) } == true
                if let why = gone(s, ended: ended, at: now) {
                    end(key, at: now)
                    changes[key] = .sessionGone(why)
                    continue
                }
                guard ended, waits(s) || isWorking(s, at: now) else { continue }
                if waits(s) { clearRequest(&s, now) }
                s.working = false
                s.turn.endTurn(at: now)
                clearWork(&s)
                sessions[key] = s
                changes[key] = .agentGone
            }
        }
        // A session whose process runs waits as long as its agent does, up
        // to a silent day, so only a Codex request in its grace, a session
        // with no process silent 10 minutes, or one silent a day has a
        // timer due.
        for (key, var s) in sessions
        where s.pendingSince != nil || (s.process == nil && now - s.lastEventAt >= SessionFold.safetyNetMs)
            || SessionFold.forgotten(s.lastEventAt, at: now) {
            let silent = s.process == nil && now - s.lastEventAt >= SessionFold.safetyNetMs
            if !silent && key != sparing { promote(&s, now) }
            if silent && (s.needsSince != nil || s.pendingSince != nil) {
                // Ten silent minutes, even for a Codex request no tick saw
                // through its grace (the Mac slept): the agent is still
                // waiting on its prompt, or gone, and with no process
                // there's no telling which. Either way it isn't working.
                // Its turn, if it goes on, still counts from its start.
                if s.needsSince != nil { changes[key] = .requestExpired }
                clearRequest(&s, now)
                s.working = false
            }
            sessions[key] = SessionFold.forgotten(s.lastEventAt, at: now) ? nil : s
        }
        fold.forgetEnds(at: now)
        return changes
    }

    /// Ends the session `key` at `now`, as its `SessionEnd` would: for an
    /// app to let you put away one that's gone when nothing could tell.
    /// Its later hooks don't bring it back; its next start or prompt does.
    /// Whether there was one.
    @discardableResult
    public func end(_ key: String, at now: Int64) -> Bool {
        guard sessions.removeValue(forKey: key) != nil else { return false }
        fold.end(key, at: now)
        return true
    }

    /// Why the silent session `s` is gone, or nil while it's there.
    /// `ended` is whether its agent's process has ended. A session that
    /// lasts as long as its process ends with it (`Lifetime`); a thread
    /// that outlives it, once its app keeps no record of it either. An
    /// idle one also ends when it was archived in its app, or when a newer
    /// thread started in its process, which runs one at a time. One that
    /// waits or works is running, whatever its app says.
    func gone(_ s: Session, ended: Bool, at now: Int64) -> Gone? {
        let life = s.lifetime
        if ended && life.endsWithProcess { return .process }
        let idle = !waits(s) && !isWorking(s, at: now)
        if idle || ended {
            switch archive(s.thread) {
            case .archived where idle: return .archived
            case .missing where ended: return .process
            default: break
            }
        }
        if idle, life.oneThreadPerProcess, let process = s.process,
           sessions.values.contains(where: { $0.key != s.key && $0.process == process && ($0.begunAt ?? .min) > s.lastEventAt }) {
            return .replaced
        }
        return nil
    }

    // MARK: - Reading

    /// Whether the session works at `now`: working, and heard from within
    /// the hour, whatever its process (`SessionFold.staleWorkMs`).
    public func isWorking(_ s: Session, at now: Int64) -> Bool {
        s.working && now - s.lastEventAt < SessionFold.staleWorkMs
    }

    /// Whether a request waits on the session, shown or in its grace.
    func waits(_ s: Session) -> Bool { s.needsSince != nil || s.pendingSince != nil }

    /// The sessions in the order to list them: those that need you (oldest
    /// first), then working, then idle, each in the order first seen.
    public func grouped(at now: Int64) -> (waiting: [Session], working: [Session], idle: [Session]) {
        let waiting = sessions.values.filter { $0.needsSince != nil }
            .sorted { ($0.needsSince!, $0.request) < ($1.needsSince!, $1.request) }
        let working = sessions.values.filter { $0.needsSince == nil && isWorking($0, at: now) }.sorted { $0.order < $1.order }
        let idle = sessions.values.filter { $0.needsSince == nil && !isWorking($0, at: now) }.sorted { $0.order < $1.order }
        return (waiting, working, idle)
    }

    /// A display copy for a permission the host independently verified on screen.
    /// Pass a live session without an existing wait. A tracked request, even
    /// one still in grace, takes precedence. Keep the copy for the lifetime
    /// of the prompt so its number stays stable. Only the request counter
    /// changes here. No event is emitted or tracked session updated.
    public func permissionDisplay(for session: Session, since: Int64) -> Session {
        guard !waits(session) else { return session }
        var display = session
        display.request = takeRequest()
        display.needsSince = since
        display.asking = .permission
        display.askers = ["": ""]
        display.working = false
        display.pendingSince = nil
        display.requestRef = nil
        return display
    }

    /// The number after `request`, back to 1 past `maxRequest`: never 0,
    /// which means none.
    public static func nextRequest(after request: Int) -> Int { request >= maxRequest ? 1 : request + 1 }

    /// A random place for request numbers to start, so they don't repeat
    /// from one launch to the next.
    public static func randomFirstRequest() -> Int { Int.random(in: 0..<maxRequest) }

    // MARK: - Rules

    /// The event's changes to its session.
    func apply(_ event: AgentEvent, _ step: SessionFold.Step, _ key: String, _ now: Int64, _ ref: Int?) -> Change? {
        let tool = event.tool
        let notice = event.notice
        // A finished call: a result with a tool (an `ElicitationResult` has none).
        let done = event.kind == .tool && event.phase == .end && tool != nil
        guard fold.admits(event, step, key: key, known: sessions[key] != nil) else { return nil }
        // Stale answers never start work, revive a session or affect a
        // different request. Only the last answer releases this desk.
        if event.agent == .codex, let id = event.inputReply {
            guard event.hook == "UserPromptSubmit", event.kind == .tool, event.phase == .end,
                  var s = sessions[key], s.inputRequests.remove(id) != nil else { return nil }
            if s.inputRequests.isEmpty {
                s.codexWaits.removeAll { $0.kind == .questions }
                s.working = s.turn.startedAt != nil
            }
            s.lastEventAt = now
            sessions[key] = s
            return .other
        }
        let place = event.cwd.map(self.place)
        var s = sessions[key] ?? Session(agent: event.agent, id: event.session, project: place?.project ?? "unknown",
                                         lastEventAt: now, order: fold.takeOrder())
        let waiting = waits(s)
        if s.turn.isStaleNotice(event, step) { return nil }
        // A session is where its events come from, except while a request
        // waits: it's named where that was made, whatever folder a sibling
        // subagent works in meanwhile.
        if let place, place.project != "unknown", !waiting {
            s.project = place.project
            s.workspace = place.workspace
        }
        if let name = event.name { s.name = name }
        if let app = event.app { s.app = app }
        if let appSession = event.appSession { s.appSession = appSession }
        if let appThread = event.appThread { s.appThread = appThread }
        if let terminal = event.terminal { s.terminal = terminal }
        if let mode = event.mode { s.mode = mode }
        if let process = event.process { s.process = process }
        updateTodos(&s, event)

        // Codex asks its hooks before routing to automatic review. Neither
        // a slow review nor a running tool proves a person sees a prompt.
        // Keep the hook's session metadata, but never create an attention
        // request from it without a verified human-facing signal.
        if step == .needsYou, event.agent == .codex {
            s.lastEventAt = now
            guard event.requiresUserInput == true else {
                sessions[key] = s
                return .other
            }
            let kind = CodexWait.Kind.permission(event.toolUseID)
            if !s.codexWaits.contains(where: { $0.kind == kind }) {
                s.codexWaits.append(CodexWait(kind: kind, tool: tool ?? "", asking: event.asking, at: now, ref: ref))
            }
            sessions[key] = s
            return .asked
        }

        if step == .needsYou {
            // A request's own hook (`PermissionRequest`, `Elicitation`) says
            // which agent asks; its `Notification` doesn't, so it's from
            // "anyone" until the hook comes. While a request waits, a
            // Notification is the same request, and a hook joins it: a
            // sibling subagent asking too, or, within 5 s of a Notification
            // that came alone, that request's own hook. With nothing
            // waiting, a Notification of the kind the request that last
            // cleared sends is its late copy if it comes within 5 s of the
            // clear, or before any tool call has started since.
            let asker = notice == nil ? event.subagent ?? "" : Self.anyone
            let kind = notice ?? (tool == nil ? "elicitation_dialog" : "permission_prompt")
            let lateCopy = notice.map(s.clearedNotices.contains) == true
                && s.clearedAt.map { now - $0 < Self.noticeLagMs || !s.calledSinceClear } == true
            if !lateCopy { s.notices.insert(kind) }
            if waiting {
                if notice == nil {
                    if Array(s.askers.keys) == [Self.anyone], s.needsSince.map({ now - $0 < Self.noticeLagMs }) == true {
                        s.askers = [:]
                    }
                    s.askers[asker] = tool ?? ""
                    s.askerCalls[asker] = event.toolUseID
                }
            } else if !lateCopy {
                s.askers = [asker: tool ?? ""]
                s.asking = event.asking
                s.requestRef = ref
                s.askerCalls[asker] = event.toolUseID
                s.needsSince = now
                s.request = takeRequest()
                s.working = false
            }
            s.lastEventAt = now
            sessions[key] = s
            return .asked
        }

        if step == .subagentStart {
            // A helper starting: the main agent delegates until it ends. Like
            // its end, it isn't activity, and answers no request.
            if let id = event.subagent { helperStarted(&s, id) }
            sessions[key] = s
            return .subagentStarted
        }

        if SessionFold.subagentsOwn(event, step) {
            // A subagent that has finished can't be waiting on a prompt, so
            // its end answers its own request: denied, it carried on and
            // ended without another tool call. It answers nobody else, not
            // even "anyone". It isn't activity either: the session doesn't
            // start working and its clock doesn't move, so it can't make an
            // idle or stale session look busy. Once no asker is left, the
            // session works again only if its turn is still going.
            // A turn-level hook from inside a subagent
            // (its `agent_id` on a `StopFailure`, say) is that subagent's
            // alone too, not the session's turn, but only its end ends it:
            // a helper that worked on with no turn open (in the
            // background, after the main agent's `Stop`) is done once none
            // of its calls runs.
            if step == .subagentEnd, let id = event.subagent {
                s.calls = s.calls.filter { $0.value.by != id }
                if s.turn.startedAt == nil, s.calls.isEmpty, s.pendingSince == nil { s.working = false }
            }
            if waiting, let id = event.subagent, s.askers.removeValue(forKey: id) != nil {
                s.askerCalls[id] = nil
                if s.askers.isEmpty {
                    clearRequest(&s, now)
                    s.working = s.turn.startedAt != nil
                } else {
                    anotherRequest(&s)
                }
            }
            // A helper seen starting returns, while its turn goes on.
            let returned = step == .subagentEnd && event.subagent.map { s.helpers.remove($0) != nil } == true
            sessions[key] = s
            return step == .subagentEnd ? .subagentEnded(returned: returned && s.turn.startedAt != nil) : .other
        }

        // Claude: the asker's next event means it moved on, and so does any
        // turn-level event. A sibling subagent's tool calls don't answer
        // another agent's request. Claude's idle notice (a stopped `turn` end
        // with no tool) is turn-level too: Claude sits at its own prompt
        // with the turn over, which it never does while a prompt is up, a
        // subagent's included, so you pressed Esc on it, which sends no hook.
        // An asker's result for another tool is a call it made alongside
        // the one that asks (Claude runs read-only calls in parallel, and
        // the main agent's Agent call runs on), so it isn't the answer. An
        // `Elicitation` (no tool) isn't a call: its answer is its
        // `ElicitationResult` or the agent's next call, never a result. A
        // request from "anyone" is answered by any event, but by a call only
        // after its first second: a sibling's can land between a
        // `Notification` and its request's own hook.
        if waiting, event.agent == .codex {
            switch step {
            case .turnEnd, .turnFailed, .turnStopped, .sessionEnd:
                clearRequest(&s, now)
            case .activity:
                if tool != Mapping.asyncQuestion {
                    resolvePermission(&s, event, done: done)
                }
            case .turnStart, .sessionStart:
                // Steering and compaction leave accepted questions open.
                s.codexWaits.removeAll { $0.kind != .questions }
                if s.codexWaits.isEmpty { s.working = s.turn.startedAt != nil }
            default: break
            }
        } else if waiting {
            let asker = event.subagent ?? ""
            let before = s.askers, ids = s.askerCalls
            defer { denied(&s, before: before, ids: ids, event) }
            let alongside = s.askers[asker].map { asked in
                if let id = ids[asker], let actual = event.toolUseID, done || asked == tool { return id != actual }
                return done && (asked.isEmpty || tool.map { $0 != asked } == true)
            } == true
            let anyoneAnswered = s.askers[Self.anyone] != nil
                && s.needsSince.map { now - $0 >= Self.noticeFirstMs } != false
            if step != .activity || anyoneAnswered {
                s.askers.removeAll()
            } else if !alongside, s.askers.removeValue(forKey: asker) != nil, !s.askers.isEmpty {
                anotherRequest(&s)
            }
            if s.askers[asker] == nil { s.askerCalls[asker] = nil }
            if s.askers.isEmpty {
                clearRequest(&s, now)
                s.working = true
            }
        }
        s.lastEventAt = now
        // The table has the answer before the event applies.
        sessions[key] = s

        var change: Change = .other
        switch step {
        case .sessionStart:
            s.begunAt = now
            change = .sessionStarted(source: event.source)
        case .turnStart:
            s.begunAt = now
            s.working = true
            s.turn.prompted(at: now)
            clearWork(&s)
            // A list all done is over: a later turn doesn't show it.
            if let todos = s.todos, todos.done >= todos.total {
                s.todos = nil
                s.tasks = [:]
            }
            change = .turnStarted
        case .activity:
            // A result that landed late leaves the turn over.
            var late = false
            if done {
                late = s.turn.callEnded(event).late
                let call = endCall(&s, event)
                change = .callEnded(call, late: late)
                // Pair with a live start. A duplicate result, a late one
                // after Stop, or an old hook with no receipt cannot ask.
                if !late, event.agent == .codex, event.hook == "PostToolUse",
                   event.requiresUserInput == true, event.asking == .input,
                   tool == Mapping.asyncQuestion, let id = event.toolUseID,
                   call?.tool == Mapping.asyncQuestion, s.turn.startedAt != nil {
                    if s.inputRequests.isEmpty {
                        s.codexWaits.append(CodexWait(kind: .questions, tool: Mapping.asyncQuestion, asking: .input,
                                                     at: now, ref: ref))
                    }
                    s.inputRequests.insert(id)
                }
            } else if let tool {
                s.turn.callStarted(event)
                s.calledSinceClear = true
                change = .callStarted(startCall(&s, event, tool: tool, now))
            }
            if !late {
                s.working = true
                s.turn.openTurn(event)
            }
        case .turnEnd, .turnFailed, .turnStopped:
            // Over, done, failed or stopped: a working session goes idle.
            // A stop ends a turn even once the safety net has made the
            // session idle: its turn went on (you approved, which sends no
            // hook), so a call's result after the stop is a late one.
            s.working = false
            let ended = s.turn.endTurn(at: now) != nil
            clearWork(&s)
            change = .turnEnded(event.outcome ?? .done, endedTurn: ended)
        case .sessionEnd:
            sessions[key] = nil
            fold.end(key, at: now)
            return .sessionEnded
        case .needsYou, .subagentStart, .subagentEnd:
            break
        }
        if s.agent == .claude, s.needsSince != nil { s.working = false }
        sessions[key] = s
        return change
    }

    /// A sibling can run the same tool. A known call ID wins. Fall back
    /// to the previous tool/next-action rule only for a single candidate
    /// missing an ID on one side. Never clear two waits with one result.
    func resolvePermission(_ s: inout Session, _ event: AgentEvent, done: Bool) {
        let exact = event.toolUseID.flatMap { id in s.codexWaits.firstIndex { $0.kind == .permission(id) } }
        let index: Int
        if let exact {
            index = exact
        } else {
            let matches = s.codexWaits.indices.filter { i in
                let wait = s.codexWaits[i]
                guard case .permission(let id) = wait.kind, id == nil || event.toolUseID == nil else { return false }
                return !done || (!wait.tool.isEmpty && wait.tool == event.tool)
            }
            guard matches.count == 1, let first = matches.first else { return }
            index = first
        }
        let wait = s.codexWaits.remove(at: index)
        if !done, case .permission(let id) = wait.kind {
            discardDeniedCall(&s, asker: "", tool: wait.tool, id: id)
        }
    }

    /// Project the earliest eligible wait onto the session. A question
    /// shows immediately, even during a permission's grace. Changing the
    /// prompt gets a new number, without resetting either wait's clock.
    func promote(_ s: inout Session, _ now: Int64) {
        guard s.agent == .codex else { return }
        let visible = s.codexWaits.first { $0.kind == s.codexFront }
        guard let first = visible ?? s.codexWaits.min(by: { $0.due < $1.due }) else {
            if waits(s) { clearRequest(&s, now) }
            return
        }
        s.askers = ["": first.tool]
        s.asking = first.asking
        s.requestRef = first.ref
        if visible == nil, first.due > now {
            s.codexFront = nil
            s.needsSince = nil
            s.pendingSince = first.at
            s.working = true
        } else {
            if s.codexFront != first.kind { s.request = takeRequest() }
            s.codexFront = first.kind
            s.needsSince = first.due
            s.pendingSince = nil
            s.working = false
        }
    }

    /// A request's number, in the order requests start showing.
    func takeRequest() -> Int {
        lastRequest = Self.nextRequest(after: lastRequest)
        return lastRequest
    }

    /// One of several askers in a session was answered, so Claude shows
    /// another's prompt now: a different request, with its own number.
    func anotherRequest(_ s: inout Session) {
        if s.needsSince != nil { s.request = takeRequest() }
    }

    /// Nobody is waiting on the session any more.
    func clearRequest(_ s: inout Session, _ now: Int64) {
        s.inputRequests.removeAll()
        s.codexWaits.removeAll()
        s.codexFront = nil
        s.askerCalls.removeAll()
        s.needsSince = nil
        s.pendingSince = nil
        s.askers.removeAll()
        s.asking = nil
        s.clearedAt = now
        s.calledSinceClear = false
        s.clearedNotices = s.notices
        s.notices = []
    }

    /// A call starting, from the main agent or a subagent.
    func startCall(_ s: inout Session, _ event: AgentEvent, tool: String, _ now: Int64) -> Call {
        callOrder += 1
        let call = Call(key: event.toolUseID ?? "#\(callOrder)", tool: tool, topic: event.topic, by: event.subagent ?? "",
                        order: callOrder, startedAt: now)
        s.calls[call.key] = call
        return call
    }

    /// A call's result: the call it ends, by `tool_use_id`, else the last
    /// one started without one, of the same tool by the same agent if
    /// there's one.
    func endCall(_ s: inout Session, _ event: AgentEvent) -> Call? {
        let key: String?
        if let id = event.toolUseID {
            key = s.calls[id] != nil ? id : nil
        } else {
            let by = event.subagent ?? "", tool = event.tool
            let unnamed = s.calls.filter { $0.key.hasPrefix("#") }
            let same = unnamed.filter { $0.value.by == by && $0.value.tool == tool }
            key = (same.isEmpty ? unnamed : same).max { $0.value.order < $1.value.order }?.key
        }
        guard let key else { return nil }
        return s.calls.removeValue(forKey: key)
    }

    /// Requests answered by something other than their call's result: the
    /// agent moved on, so you denied the call, which sends no hook.
    /// Each asker's latest call of the tool it asked for
    /// never runs, so it isn't running any more. `before` is who asked, and
    /// for which tool, before `event`.
    func denied(_ s: inout Session, before: [String: String], ids: [String: String], _ event: AgentEvent) {
        for (asker, tool) in before where !tool.isEmpty && s.askers[asker] == nil {
            let result = event.kind == .tool && event.phase == .end && (event.subagent ?? "") == asker
                && event.tool == tool
            guard !result else { continue }
            discardDeniedCall(&s, asker: asker, tool: tool, id: ids[asker])
        }
    }

    func discardDeniedCall(_ s: inout Session, asker: String, tool: String, id: String?) {
        if let id {
            if s.calls[id]?.by == asker { s.calls[id] = nil }
            return
        }
        let latest = s.calls.filter { $0.value.by == asker && $0.value.tool == tool }
            .max { $0.value.order < $1.value.order }
        if let key = latest?.key { s.calls[key] = nil }
    }

    /// A helper starting (`SubagentStart`): the calls running are waiting
    /// on it, so an `Agent` or `Task` call's end isn't its return.
    func helperStarted(_ s: inout Session, _ id: String) {
        s.helpers.insert(id)
        for key in s.calls.keys { s.calls[key]?.sawSubagent = true }
    }

    /// A tool call's word on the agent's to-do list. The main agent's
    /// whole list replaces it (a subagent's is its own). A task is kept by
    /// its ID, whoever changes it, and deleted, it's gone. A task created
    /// when every task on the list is completed starts a new list: the old
    /// one is done.
    func updateTodos(_ s: inout Session, _ event: AgentEvent) {
        if let total = event.todosTotal {
            guard event.subagent == nil else { return }
            s.tasks = [:]
            s.todos = total > 0 ? Todos(done: min(event.todosDone ?? 0, total), total: total) : nil
            return
        }
        guard let id = event.todoID else { return }
        if event.tool == "TaskCreate", s.tasks.values.allSatisfy({ $0 == "completed" }) { s.tasks = [:] }
        if event.todoStatus == "deleted" {
            s.tasks[id] = nil
        } else {
            s.tasks[id] = event.todoStatus ?? s.tasks[id] ?? "pending"
        }
        let done = s.tasks.values.filter { $0 == "completed" }.count
        s.todos = s.tasks.isEmpty ? nil : Todos(done: done, total: s.tasks.count)
    }

    /// A turn starting or ending: its calls and helpers are over.
    func clearWork(_ s: inout Session) {
        s.calls.removeAll()
        s.helpers.removeAll()
    }
}
