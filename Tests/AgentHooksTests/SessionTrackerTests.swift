import AgentHooks
import Foundation
import Testing

/// Sessions and "needs you", through the public API only, as an
/// app sees them. The app that grew these rules pins every case in its own
/// tests too; these are the ones an app most relies on.
@Suite final class SessionTrackerTests {
    let tracker = SessionTracker(firstRequest: 100, place: { Place(project: ($0 as NSString).lastPathComponent) },
                                 archive: { _ in .open })
    var now: Int64 = 1_000_000

    @discardableResult
    func send(_ kind: AgentEvent.Kind, _ phase: AgentEvent.Phase, _ hook: String, agent: Agent = .claude,
              session: String = "s1", after ms: Int64 = 100,
              _ configure: (inout AgentEvent) -> Void = { _ in }) -> SessionTracker.Change? {
        now += ms
        var e = AgentEvent(agent: agent, kind: kind, phase: phase, hook: hook, session: session, at: now, cwd: "/w/landing")
        configure(&e)
        return tracker.handle(e)
    }

    func state(_ key: String = "claude/s1") -> String {
        let (waiting, working, _) = tracker.grouped(at: now)
        if waiting.contains(where: { $0.key == key }) { return "needs_you" }
        if working.contains(where: { $0.key == key }) { return "working" }
        return tracker.sessions[key] == nil ? "gone" : "idle"
    }

    /// A context compacted mid-turn is a session start that changes
    /// nothing: the turn works on.
    @Test func aCompactedContextLeavesTheTurnWorking() {
        send(.session, .start, "SessionStart") { $0.source = "startup" }
        send(.turn, .start, "UserPromptSubmit")
        #expect(send(.session, .start, "PostCompact", { $0.source = Mapping.compacted }) == .sessionStarted(source: "compact"))
        #expect(state() == "working")
    }

    @Test func aTurnWorksThenGoesIdle() {
        #expect(send(.session, .start, "SessionStart") { $0.source = "resume" } == .sessionStarted(source: "resume"))
        #expect(state() == "idle")
        #expect(send(.turn, .start, "UserPromptSubmit") == .turnStarted)
        #expect(state() == "working")
        #expect(tracker.sessions["claude/s1"]?.project == "landing")
        guard case .callStarted(let call)? = send(.tool, .start, "PreToolUse", { $0.tool = "Bash"; $0.toolUseID = "t1"; $0.topic = "tests" })
        else { Issue.record("no call started"); return }
        #expect(call.topic == "tests")
        #expect(tracker.sessions["claude/s1"]?.calls.count == 1)
        #expect(send(.tool, .end, "PostToolUse", { $0.tool = "Bash"; $0.toolUseID = "t1" }) == .callEnded(call, late: false))
        #expect(send(.turn, .end, "Stop") { $0.outcome = .done } == .turnEnded(.done, endedTurn: true))
        #expect(state() == "idle")
        #expect(send(.session, .end, "SessionEnd") == .sessionEnded)
        #expect(state() == "gone")
    }

    @Test func claudesRequestShowsAtOnceAndItsCallAnswersIt() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Bash"; $0.asking = .permission }
        #expect(state() == "needs_you")
        #expect(tracker.sessions["claude/s1"]?.request == 101, "numbers count on from firstRequest")
        #expect(tracker.sessions["claude/s1"]?.asking == .permission)
        send(.tool, .start, "PreToolUse") { $0.tool = "Bash" }
        #expect(state() == "working", "the call ran: you approved")
    }

    @Test func codexsRequestWaitsForItsGrace() {
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        send(.tool, .wait, "PermissionRequest", agent: .codex) { $0.tool = "shell"; $0.requiresUserInput = true }
        let asked = now
        #expect(state("codex/s1") == "working", "its reviewer may still approve it")
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        #expect(state("codex/s1") == "needs_you")
        #expect(tracker.sessions["codex/s1"]?.needsSince == asked + 2000)

        send(.tool, .wait, "PermissionRequest", agent: .codex, session: "s2") { $0.tool = "shell"; $0.requiresUserInput = true }
        send(.tool, .start, "PreToolUse", agent: .codex, session: "s2", after: 500) { $0.tool = "shell" }
        now += 5000
        tracker.advance(to: now)
        #expect(state("codex/s2") == "working", "answered inside the grace: never shown")
        #expect(SessionTracker.codexGraceMs == 2000)
    }

    private func question(_ id: String, start: Bool = true) {
        if start {
            send(.tool, .start, "PreToolUse", agent: .codex) { $0.tool = "request_user_input_async"; $0.toolUseID = id }
        }
        send(.tool, .end, "PostToolUse", agent: .codex) {
            $0.tool = "request_user_input_async"; $0.toolUseID = id
            $0.requiresUserInput = true; $0.asking = .input
        }
    }

    private func reply(_ id: String, session: String = "s1") {
        send(.tool, .end, "UserPromptSubmit", agent: .codex, session: session) { $0.inputReply = id }
    }

    @Test func onlyTheLastMatchingCodexReplyReleasesTheDesk() {
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        let turn = now
        question("call_a")
        let asked = now
        question("call_b")
        send(.tool, .wait, "PermissionRequest", agent: .codex) { $0.tool = "shell" }
        send(.tool, .start, "PreToolUse", agent: .codex) { $0.tool = "web_search"; $0.toolUseID = "call_web" }
        send(.tool, .end, "PostToolUse", agent: .codex) { $0.tool = "web_search"; $0.toolUseID = "call_web" }
        reply("call_a", session: "s2")
        reply("call_unknown")
        #expect(state("codex/s2") == "gone")
        #expect(tracker.sessions["codex/s1"]?.inputRequests == ["call_a", "call_b"])
        reply("call_b")
        reply("call_b")
        question("call_b", start: false)
        #expect(tracker.sessions["codex/s1"]?.inputRequests == ["call_a"])
        #expect(tracker.sessions["codex/s1"]?.needsSince == asked)
        #expect(state("codex/s1") == "needs_you")
        reply("call_a")
        question("call_a", start: false)
        #expect(state("codex/s1") == "working")
        #expect(tracker.sessions["codex/s1"]?.turn.startedAt == turn)
    }

    @Test func lateCodexQuestionsAndRepliesCannotReopenAFinishedTurn() {
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        question("call_open")
        send(.tool, .start, "PreToolUse", agent: .codex) { $0.tool = "request_user_input_async"; $0.toolUseID = "call_late" }
        send(.turn, .end, "Stop", agent: .codex) { $0.outcome = .done }
        question("call_late", start: false)
        reply("call_open")
        #expect(state("codex/s1") == "idle")
        #expect(tracker.sessions["codex/s1"]?.inputRequests.isEmpty == true)
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        question("call_new")
        reply("call_open")
        #expect(tracker.sessions["codex/s1"]?.inputRequests == ["call_new"])
    }

    @Test func anUnverifiedCodexPermissionHookNeverNeedsThePerson() {
        for verified in [nil, false] as [Bool?] {
            let session = verified == nil ? "unknown-reviewer" : "automatic-reviewer"
            send(.turn, .start, "UserPromptSubmit", agent: .codex, session: session)
            send(.tool, .start, "PreToolUse", agent: .codex, session: session) { $0.tool = "Bash"; $0.toolUseID = session }
            send(.tool, .wait, "PermissionRequest", agent: .codex, session: session) {
                $0.tool = "Bash"; $0.requiresUserInput = verified
            }
            now += 120_000  // a slow reviewer, or a command already running
            tracker.advance(to: now)
            #expect(state("codex/" + session) == "working")
            #expect(tracker.sessions["codex/" + session]?.needsSince == nil)
            #expect(tracker.sessions["codex/" + session]?.pendingSince == nil)
            send(.tool, .end, "PostToolUse", agent: .codex, session: session) { $0.tool = "Bash"; $0.toolUseID = session }
            #expect(state("codex/" + session) == "working")
        }
    }

    @Test func anUnverifiedSiblingDoesNotCreateOrReplaceAVerifiedRequest() {
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        send(.tool, .wait, "PermissionRequest", agent: .codex) {
            $0.tool = "Bash"; $0.requiresUserInput = true
        }
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        let request = tracker.sessions["codex/s1"]?.request
        send(.tool, .wait, "PermissionRequest", agent: .codex) { $0.tool = "Edit" }
        #expect(state("codex/s1") == "needs_you")
        #expect(tracker.sessions["codex/s1"]?.request == request)
        #expect(tracker.sessions["codex/s1"]?.askers == ["": "Bash"])
    }

    @Test func aSameToolSiblingDoesNotClearTheAskingCall() {
        for agent in [Agent.claude, .codex] {
            let key = agent.rawValue + "/s1"
            send(.turn, .start, "UserPromptSubmit", agent: agent)
            for id in ["call_a", "call_b"] {
                send(.tool, .start, "PreToolUse", agent: agent) { $0.tool = "Bash"; $0.toolUseID = id }
            }
            send(.tool, .wait, "PermissionRequest", agent: agent) {
                $0.tool = "Bash"; $0.toolUseID = "call_a"; $0.asking = .permission
                if agent == .codex { $0.requiresUserInput = true }
            }
            now += SessionTracker.codexGraceMs
            tracker.advance(to: now)
            let request = tracker.sessions[key]?.request
            #expect(state(key) == "needs_you")
            send(.tool, .end, "PostToolUse", agent: agent) { $0.tool = "Bash"; $0.toolUseID = "call_b" }
            #expect(state(key) == "needs_you")
            #expect(tracker.sessions[key]?.request == request)
            send(.tool, .start, "PreToolUse", agent: agent) { $0.tool = "Bash"; $0.toolUseID = "call_c" }
            #expect(state(key) == "needs_you")
            send(.tool, .end, "PostToolUse", agent: agent) { $0.tool = "Bash"; $0.toolUseID = "call_a" }
            #expect(state(key) == "working")
        }
    }

    // A verified permission is injected by the caller. No raw Codex
    // PermissionRequest, including one with a matching call ID, verifies it.
    private func permission(_ id: String = "call_p", ref: Int = 10) {
        now += 100
        tracker.handle(AgentEvent(agent: .codex, kind: .tool, phase: .wait, hook: "VerifiedAttention",
                                  session: "s1", at: now, tool: "shell", toolUseID: id,
                                  asking: .permission, requiresUserInput: true), ref: ref)
    }

    private func result(_ id: String = "call_p") {
        send(.tool, .end, "PostToolUse", agent: .codex) { $0.tool = "shell"; $0.toolUseID = id }
    }

    @Test func aPermissionDisplayBorrowsOnlyARequestNumber() throws {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        permission()
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        result()
        let live = try #require(tracker.sessions[key])
        let shown = tracker.permissionDisplay(for: live, since: now + 50)
        #expect(shown.key == key)
        #expect(shown.project == live.project)
        #expect(shown.lastEventAt == live.lastEventAt)
        #expect(shown.request == 102)
        #expect(shown.needsSince == now + 50)
        #expect(shown.asking == .permission)
        #expect(shown.askers == ["": ""])
        #expect(!shown.working)
        #expect(shown.pendingSince == nil)
        #expect(shown.requestRef == nil, "a display has no event, even after a tracked request")
        #expect(state(key) == "working")
        #expect(tracker.sessions[key]?.request == live.request)
        #expect(tracker.sessions[key]?.needsSince == nil)
        #expect(tracker.grouped(at: now).waiting.isEmpty)

        question("call_q")
        #expect(tracker.sessions[key]?.request == 103)
        #expect(tracker.sessions[key]?.asking == .input)
        #expect(shown.request == 102)
    }

    @Test func aPermissionDisplayDefersToPendingAndVisibleRequests() throws {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        permission()
        let pending = try #require(tracker.sessions[key])
        let duringGrace = tracker.permissionDisplay(for: pending, since: now)
        #expect(duringGrace.pendingSince == now)
        #expect(duringGrace.needsSince == nil)
        #expect(tracker.lastRequest == 100)

        question("call_q")
        let waiting = try #require(tracker.sessions[key])
        let duringQuestion = tracker.permissionDisplay(for: waiting, since: now + 20)
        #expect(duringQuestion.asking == .input)
        #expect(duringQuestion.needsSince == waiting.needsSince)
        #expect(duringQuestion.request == waiting.request)
        #expect(tracker.lastRequest == 101)
    }

    @Test func twoVerifiedCallsKeepSeparateDeadlinesAndIgnoreAmbiguousResults() {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        permission("call_a")
        let firstDue = now + SessionTracker.codexGraceMs
        permission("call_b", ref: 11)
        let secondDue = now + SessionTracker.codexGraceMs
        permission("call_a", ref: 12)
        now = secondDue
        tracker.advance(to: now)
        let first = tracker.sessions[key]?.request
        #expect(tracker.sessions[key]?.needsSince == firstDue)
        #expect(tracker.sessions[key]?.requestRef == 10)
        send(.tool, .end, "PostToolUse", agent: .codex) { $0.tool = "shell" }
        #expect(tracker.sessions[key]?.request == first)
        result("call_a")
        #expect(tracker.sessions[key]?.needsSince == secondDue)
        #expect(tracker.sessions[key]?.requestRef == 11)
        #expect(tracker.sessions[key]?.request != first)
        send(.tool, .end, "PostToolUse", agent: .codex) { $0.tool = "shell" }
        #expect(state(key) == "working", "a single candidate preserves the fallback for older clients")
    }

    @Test func aConfirmedQuestionOutlivesTheVisiblePermission() {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        send(.tool, .start, "PreToolUse", agent: .codex) { $0.tool = "request_user_input_async"; $0.toolUseID = "call_q" }
        permission()
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        let shown = tracker.sessions[key]?.request
        question("call_q", start: false)
        let asked = now
        #expect(tracker.sessions[key]?.inputRequests == ["call_q"])
        #expect(tracker.sessions[key]?.request == shown)
        #expect(tracker.sessions[key]?.asking == .permission)
        result()
        #expect(state(key) == "needs_you")
        #expect(tracker.sessions[key]?.asking == .input)
        #expect(tracker.sessions[key]?.request != shown)
        #expect(tracker.sessions[key]?.needsSince == asked)
        #expect(tracker.sessions[key]?.askers == ["": "request_user_input_async"])
        reply("call_q")
        #expect(state(key) == "working")
    }

    @Test func replyingToQuestionsDoesNotResolveTheOverlappingPermission() {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        question("call_q")
        let shown = tracker.sessions[key]?.request
        permission()
        let due = now + SessionTracker.codexGraceMs
        question("call_r")
        now = due + 100
        tracker.advance(to: now)
        reply("call_r")
        #expect(tracker.sessions[key]?.request == shown)
        #expect(tracker.sessions[key]?.asking == .input)
        #expect(tracker.sessions[key]?.askers == ["": "request_user_input_async"])
        reply("call_q")
        #expect(state(key) == "needs_you")
        #expect(tracker.sessions[key]?.asking == .permission)
        #expect(tracker.sessions[key]?.request != shown)
        #expect(tracker.sessions[key]?.needsSince == due)
        #expect(tracker.sessions[key]?.requestRef == 10)
        result()
        #expect(state(key) == "working")
    }

    @Test func aQuestionShowsDuringGraceAndThePendingPermissionKeepsItsDeadline() {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        permission()
        let asked = now
        question("call_q")
        #expect(state(key) == "needs_you")
        #expect(tracker.sessions[key]?.asking == .input)
        reply("call_q")
        #expect(tracker.sessions[key]?.pendingSince == asked)
        #expect(state(key) == "working")
        now = asked + SessionTracker.codexGraceMs
        tracker.advance(to: now)
        #expect(state(key) == "needs_you")
        #expect(tracker.sessions[key]?.asking == .permission)
        result()
        #expect(state(key) == "working")
    }

    @Test func aHiddenPermissionCanFinishBeforeTheLastReplyAndCannotComeBack() {
        let key = "codex/s1"
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        question("call_q")
        let request = tracker.sessions[key]?.request
        permission()
        result()
        #expect(tracker.sessions[key]?.request == request)
        reply("call_q")
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        #expect(state(key) == "working")
        permission("call_next")
        question("call_next_q")
        send(.turn, .end, "Interrupt", agent: .codex) { $0.outcome = .stopped }
        reply("call_next_q")
        now += SessionTracker.codexGraceMs
        tracker.advance(to: now)
        #expect(state(key) == "idle")
        #expect(tracker.sessions[key]?.inputRequests.isEmpty == true)
        #expect(tracker.sessions[key]?.pendingSince == nil)
    }

    @Test func aNotificationAndItsOwnHookCountOnce() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "Notification") { $0.notice = "permission_prompt" }
        let first = tracker.sessions["claude/s1"]?.request
        send(.tool, .wait, "PermissionRequest", after: 50) { $0.tool = "Bash" }
        #expect(tracker.sessions["claude/s1"]?.request == first, "the same request")
        #expect(tracker.sessions["claude/s1"]?.askers == ["": "Bash"], "its own hook takes it over")
        send(.tool, .end, "PostToolUse") { $0.tool = "Bash" }
        #expect(state() == "working")
        send(.tool, .wait, "Notification", after: 200) { $0.notice = "permission_prompt" }
        #expect(state() == "working", "a late copy of the request that just cleared")
    }

    @Test func aSubagentAskingBesideItsParentIsAnotherRequest() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Bash" }
        let first = tracker.sessions["claude/s1"]!.request
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Edit"; $0.subagent = "a1" }
        #expect(tracker.sessions["claude/s1"]?.askers == ["": "Bash", "a1": "Edit"])
        send(.tool, .start, "PreToolUse") { $0.tool = "Bash" }
        #expect(state() == "needs_you", "the subagent still asks")
        #expect(tracker.sessions["claude/s1"]!.request > first, "a new request, so an app alerts again")
    }

    @Test func theSafetyNetClearsASilentRequest() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Bash" }
        now += SessionFold.safetyNetMs - 1
        #expect(tracker.advance(to: now).isEmpty, "not yet")
        now += 1
        #expect(tracker.advance(to: now) == ["claude/s1": .requestExpired], "the app hears why it cleared")
        #expect(state() == "idle")
        #expect(tracker.advance(to: now).isEmpty, "once")
        #expect(SessionFold.safetyNetMs == 600_000)
    }

    /// An event after the silence finds its session's request already
    /// expired, when the app advanced to its time first.
    @Test func advancingBeforeAnEventHearsTheTimersItWouldRun() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Bash" }
        now += SessionFold.safetyNetMs
        var e = AgentEvent(agent: .claude, kind: .tool, phase: .start, hook: "PreToolUse", session: "s1", at: now,
                           cwd: "/w/landing")
        e.tool = "Bash"
        #expect(tracker.advance(to: e.at, sparing: e.key) == ["claude/s1": .requestExpired])
        #expect(tracker.handle(e) != nil)
        #expect(state() == "working")
    }

    /// A Codex request expires only once it has shown: one still in its
    /// grace was never seen.
    @Test func aCodexRequestInItsGraceDoesntExpire() {
        send(.turn, .start, "UserPromptSubmit", agent: .codex)
        send(.tool, .wait, "PermissionRequest", agent: .codex) { $0.tool = "Bash"; $0.requiresUserInput = true }
        now += SessionFold.safetyNetMs
        #expect(tracker.advance(to: now).isEmpty)
        #expect(state("codex/s1") == "idle")
    }

    @Test func aHookAfterItsSessionEndedIsLetGo() {
        send(.turn, .start, "UserPromptSubmit")
        send(.session, .end, "SessionEnd")
        #expect(send(.tool, .wait, "Notification") { $0.notice = "permission_prompt" } == nil)
        #expect(state() == "gone")
        #expect(send(.turn, .start, "UserPromptSubmit") == .turnStarted, "a new prompt brings it back")
    }

    /// Stop pressed in the Claude app, on a prompt or between calls: only
    /// `Interrupt` comes, with no idle notice after it.
    @Test func anInterruptAloneClearsARequestAndEndsTheTurn() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .wait, "PermissionRequest") { $0.tool = "Bash"; $0.asking = .permission }
        #expect(state() == "needs_you")
        #expect(send(.turn, .end, "Interrupt") { $0.outcome = .stopped } == .turnEnded(.stopped, endedTurn: true))
        #expect(state() == "idle")
        send(.turn, .start, "UserPromptSubmit")
        send(.turn, .end, "Interrupt") { $0.outcome = .stopped }
        #expect(state() == "idle")
    }

    @Test func anIdleNoticeFromBeforeThePromptIsStale() {
        send(.turn, .start, "UserPromptSubmit")
        #expect(send(.turn, .end, "Notification", after: 5000) { $0.outcome = .stopped; $0.notice = "idle_prompt" } == nil)
        #expect(state() == "working")
        #expect(send(.turn, .end, "Notification", after: SessionFold.idleNoticeMinMs) {
            $0.outcome = .stopped
            $0.notice = "idle_prompt"
        } == .turnEnded(.stopped, endedTurn: true))
    }

    @Test func aSilentSessionIsForgotten() {
        send(.turn, .start, "UserPromptSubmit")
        now += SessionFold.staleWorkMs
        #expect(state() == "idle", "an hour silent isn't working")
        now += SessionFold.forgetMs
        tracker.advance(to: now)
        #expect(state() == "gone")
    }

    @Test func aHelperReturnsWhileItsTurnGoesOn() {
        send(.turn, .start, "UserPromptSubmit")
        #expect(send(.subagent, .start, "SubagentStart") { $0.subagent = "a1" } == .subagentStarted)
        #expect(tracker.sessions["claude/s1"]?.helpers == ["a1"])
        #expect(send(.subagent, .end, "SubagentStop") { $0.subagent = "a1" } == .subagentEnded(returned: true))
    }

    /// A turn's number counts your prompts since the tracker first saw the
    /// session. A turn a call opens with no prompt keeps the number before
    /// it, and a session that ends starts again from 1.
    @Test func aTurnsNumberCountsThePrompts() {
        func number() -> Int? { tracker.sessions["claude/s1"]?.turn.number }
        send(.session, .start, "SessionStart")
        #expect(number() == 0)
        send(.turn, .start, "UserPromptSubmit")
        #expect(number() == 1)
        send(.turn, .end, "Stop") { $0.outcome = .done }
        send(.tool, .start, "PreToolUse") { $0.tool = "Bash" }
        #expect(tracker.sessions["claude/s1"]?.turn.startedAt != nil, "a call opened a turn")
        #expect(number() == 1, "with no prompt")
        send(.turn, .start, "UserPromptSubmit")
        #expect(number() == 2)
        send(.session, .end, "SessionEnd")
        send(.turn, .start, "UserPromptSubmit")
        #expect(number() == 1)
    }

    /// A result that comes without its topic (its hook line was cut short)
    /// can read its call's start before the tracker handles it: by its
    /// `tool_use_id`, else the last call's.
    @Test func aResultFindsItsCallsStart() {
        send(.turn, .start, "UserPromptSubmit")
        send(.tool, .start, "PreToolUse") { $0.tool = "Bash"; $0.toolUseID = "t1"; $0.topic = "tests" }
        let started = now
        send(.tool, .start, "PreToolUse") { $0.tool = "Read"; $0.toolUseID = "t2" }
        var result = AgentEvent(agent: .claude, kind: .tool, phase: .end, hook: "PostToolUse", session: "s1", at: now + 100)
        result.tool = "Bash"
        result.toolUseID = "t1"
        let start = tracker.sessions["claude/s1"]?.turn.callStart(for: result)
        #expect(start?.at == started)
        #expect(start?.topic == "tests")
        result.toolUseID = nil
        #expect(tracker.sessions["claude/s1"]?.turn.callStart(for: result)?.topic == nil, "the last call's: t2")
    }

    @Test func requestNumbersWrapPastTheirLimit() {
        #expect(SessionTracker.nextRequest(after: SessionTracker.maxRequest) == 1)
        #expect(SessionTracker.nextRequest(after: 7) == 8)
    }
}
