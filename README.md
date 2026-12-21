<p align="center">
  <img src="media/watch.gif" width="620" alt="Examples/watch.sh: two sessions start, both go to work, Claude's needs you for permission to run the tests, then it works on and goes idle">
</p>

<h1 align="center">🪝 agent-hooks</h1>

<p align="center">
  <b>Tells you which of your coding agents needs you.</b>
</p>

<p align="center">
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-black?logo=apple">
  <img alt="Swift 6.0+" src="https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white">
  <img alt="Dependencies: Foundation only" src="https://img.shields.io/badge/dependencies-Foundation%20only-brightgreen">
  <img alt="MIT licence" src="https://img.shields.io/badge/licence-MIT-blue">
</p>

You've got three Claude sessions and two Codex threads going, and one of
them has been waiting on you for ten minutes. agent-hooks knows which.
For every session, it tells you whether it's **working**, **idle** or
**needs you**.

- 🪝 **Installs once** for both Claude Code and Codex, and keeps its hooks up to date.
- 📨 **Speaks one language**: every hook, from either agent, becomes the same event.
- 🚦 **Keeps the list** of sessions, with the fiddly "needs you" rules already worked out.
- 🧩 **Lets you build on it**: a command line, a Swift library, and a socket any number of apps can listen on.
- 🤐 **Keeps quiet**: no prompts, commands, output or files leave the hook, and nothing goes over the network.

It only watches: it can't approve, deny or block anything an agent does,
and if nobody is listening, the hook gives up in milliseconds.

## How it works

Claude Code and Codex can run a command at set moments: a prompt sent, a
tool about to run, a permission asked, a turn finished. Those are
**hooks**. agent-hooks puts a tiny program in each one, and turns what
they report into sessions.

```mermaid
flowchart LR
    A["Claude Code / Codex"] -- "runs on every hook" --> K["agent-hook"]
    K -- "one JSON line" --> S["every app listening"]
    S --> E["events<br/><i>one shape, any agent</i>"]
    E --> T["sessions<br/><i>working · idle · needs you</i>"]
```

agent-hooks is one Swift package with three pieces. The library is the
base, and the command line is that library made usable from a terminal.
Only the hook client stands apart: it's kept tiny so it starts fast.

| Piece | What it is |
| --- | --- |
| `AgentHooks` | **The library, and the base of everything.** Turns hooks into events and events into sessions, and installs and repairs the hooks. Use it in your own Swift app |
| `agent-hooks` | **The command line**, built on the library. Installs, checks and removes the hooks, and prints what's happening |
| `agent-hook` | **The hook client** (no s). The tiny program the agents run on every hook. It keeps a few plain facts, sends one line, and exits. It can't slow an agent down or block it |

- **Installing is safe to repeat.** It edits three files:
  `~/.claude/settings.json` and `~/.codex/hooks.json`, where it touches
  only its own entries, and `~/.codex/config.toml`, where it turns on
  `hooks = true` under `[features]`. `status` says if they're out
  of date, and an app can repair them every time it launches.
- **There's no background service.** Each app listens on a socket of its
  own in `~/.agent-hooks/sockets/`, and the client sends to all of them.
- **Your words stay put.** The client sends the hook's name, the
  session, the folder, the tool's name, the permission mode, which app
  the agent runs in and which of its terminal's tabs, the agent's
  process ID (so a session ends when its agent is gone), an edit's lines
  added and removed and its file type, a command's program from a closed
  list (`grep`, `git log`, else `run`), the to-do list's items done and in
  all (counts only), and the thread's title as that app
  shows it (which can sum up your prompt). Commands, output, files and transcripts never
  leave it; your prompt, the agent's last message, any program's name,
  a glimpse of each call (a file's name, a word it searched for, never
  anything shaped like a key) and the few words that name a helper's job
  do only if you
  install with `--keep-text`, and a notice the agent's harness types as
  a prompt (Claude Code's that a background command finished) never
  does. Lines go only to sockets in
  `~/.agent-hooks/sockets/`, a folder only you can write to.

## The unified event

Claude and Codex each have their own hooks, with their own names and
fields. agent-hooks turns every one of them into the same **event**, so
you never have to learn either agent's dialect.

Each event says two things:

- **Its kind**, what it's about: the whole `session`, one `turn` (your
  prompt and the agent's answer), one `tool` call, or a `subagent`.
- **Its phase**, where that thing is: `start`, `wait` (on you), or `end`.

| What happened | Claude Code's hook | Codex's hook | The event |
| --- | --- | --- | --- |
| A session opened | `SessionStart` | `SessionStart` | `session` `start` |
| Its context was compacted | `SessionStart` | `PostCompact` | `session` `start`, with `source` `compact` |
| You sent a prompt | `UserPromptSubmit` | `UserPromptSubmit` | `turn` `start` |
| A tool is about to run | `PreToolUse` | `PreToolUse` | `tool` `start` |
| The agent asks your permission | `PermissionRequest` | `PermissionRequest` | `tool` `wait` |
| The agent asks you a question | `Elicitation` | | `tool` `wait` |
| Codex posts a question or receives its reply | | `PostToolUse`, `UserPromptSubmit` | `tool` `end` with input evidence |
| A tool finished | `PostToolUse`, `PostToolUseFailure` | `PostToolUse` | `tool` `end` |
| The agent finished its turn | `Stop`, `StopFailure` | `Stop` | `turn` `end` |
| You pressed Esc or Stop | `Interrupt` (2.1.335 and later), an interrupted tool call | `Interrupt` | `turn` `end` |
| A subagent started, or finished | `SubagentStart`, `SubagentStop` | | `subagent` `start`, `end` |
| The session closed | `SessionEnd` | `SessionEnd` | `session` `end` |

The library's `SessionTracker` follows the events and keeps each session
**working**, **idle** or **needs you**, with its turn and its to-do list.
Codex's `PermissionRequest` runs before automatic approval routing. Permission
alerts require an independently verified prompt with
`AgentEvent.requiresUserInput = true` and a two-second grace period. The
permission hook alone cannot provide this evidence.

A host that independently verifies a visible prompt can also use
`permissionDisplay(for:since:)` for display alone. Pass a live session
with no open or pending request. Retain that copy for a stable request
number while the prompt is visible. Tracked requests take precedence.
This consumes one request number and leaves the tracked session unchanged.

Codex can keep working while a question is open. When a live
`request_user_input_async` call returns `accepted: true`, the tracker marks
that session **needs you** immediately. Only a matching structured reply
answers each question. The last answer clears the question wait. An overlapping
verified approval stays pending until its own call resolves. The first visible
request stays in front, and the next keeps its original wait time. Ending the
turn closes unanswered questions. The hook omits the question and reply text.

For Claude and Codex, a result with a different call ID cannot answer a
permission request just because two calls used the same tool. Older clients
without call IDs still use the available tool and activity signals.

Apps can use `Places(background: true)` for project names: it returns a
path-derived or cached name immediately, with optional Git metadata read
in the background by at most four workers. A blocked folder cannot stall
the listener or startup replay. The default synchronous cache is retained
for callers that need an immediate Git lookup.
A session needs you for as long as its agent waits, up to a silent day.
It ends without its `SessionEnd` too: when its agent's process ends,
when you archive it in the Claude or Codex app, or when a newer thread
takes its process (`/clear`); its next prompt brings it back. A turn
silent an hour isn't working, since its end may have been lost. [ARCHITECTURE.md](ARCHITECTURE.md)
lists every field an event carries.

## One event, start to finish

Claude wants to run your tests and asks your permission.

**1. Claude runs the hook.** It pipes `agent-hook claude` the whole request:

```json
{
  "hook_event_name": "PermissionRequest",
  "session_id": "s1",
  "cwd": "/Users/you/src/landing",
  "permission_mode": "default",
  "transcript_path": "…",
  "tool_name": "Bash",
  "tool_input": {"command": "npm test", "description": "Run the tests"}
}
```

**2. The client keeps a few facts** and sends them to every listening app.
The command is gone; the app the agent runs in, where in its terminal,
and the agent's process are added:

```json
{
  "agent": "claude",
  "app": "com.mitchellh.ghostty",
  "cwd": "/Users/you/src/landing",
  "hook": "PermissionRequest",
  "mode": "default",
  "pid": 17881,
  "pid_start": 1791706851309,
  "session": "s1",
  "terminal": {"program": "ghostty", "tty": "/dev/ttys003"},
  "tool": "Bash",
  "ts": 1791707031722
}
```

**3. It becomes an event**, the same shape whichever agent sent it: a
`tool` wait, asking for `permission`.

```json
{
  "agent": "claude",
  "kind": "tool",
  "phase": "wait",
  "asking": "permission",
  "hook": "PermissionRequest",
  "session": "s1",
  "tool": "Bash",
  "cwd": "/Users/you/src/landing",
  "app": "com.mitchellh.ghostty",
  "terminal": {"program": "ghostty", "tty": "/dev/ttys003"},
  "mode": "default",
  "process": {"pid": 17881, "started": 1791706851309},
  "at": 1791707031722
}
```

**4. The session needs you.** `agent-hooks tail --sessions` prints the
event above, then the session's new state, each as one line:

```json
{"agent":"claude","app":"com.mitchellh.ghostty","asking":"permission","at":1791707031722,"cwd":"/Users/you/src/landing","hook":"PermissionRequest","kind":"tool","mode":"default","phase":"wait","process":{"pid":17881,"started":1791706851309},"session":"s1","terminal":{"program":"ghostty","tty":"/dev/ttys003"},"tool":"Bash"}
{"asking":"permission","at":1791707031722,"project":"landing","session":"claude/s1","state":"needs_you"}
```

When you approve, the tests run and `PostToolUse` arrives as a `tool`
end: the session is working again. `Stop` ends the turn, and it's idle.

## Get started

You need macOS 13 or later and Swift 6.0 or later (Xcode, or the Command Line Tools:
`xcode-select --install`). It's macOS only, and tested against Claude
Code 2.1.263 and Codex CLI 0.153.4
([the fixtures](Tests/AgentHooksTests/Fixtures/VERSIONS.md)).
`Examples/watch.sh` needs `jq` (`brew install jq` if your macOS doesn't
have it).

1. **Build it**, and copy both programs somewhere they'll stay. The hooks
   run the `agent-hook` sitting next to `agent-hooks`, so cleaning the
   build folder would break them.

   ```sh
   git clone https://github.com/Mellow-Machines-Lab/AgentHooks.git && cd AgentHooks
   swift build -c release
   mkdir -p ~/.local/bin && cp .build/release/agent-hooks .build/release/agent-hook ~/.local/bin/
   ```

2. **Install the hooks** with `~/.local/bin/agent-hooks install`. It
   edits `~/.claude/settings.json`, `~/.codex/hooks.json` and
   `~/.codex/config.toml`, for each agent whose folder is there. With
   neither folder, it stops with `agent-hooks: found neither ~/.claude
   nor ~/.codex; name the agent`: name it (`agent-hooks install claude`)
   or create its folder. Then restart your open agent sessions so they
   pick the hooks up.
3. **Watch.** With `~/.local/bin` on your `PATH`, run `Examples/watch.sh`
   and see the GIF above happen for real.

## Usage

### From the command line

| To | Run |
| --- | --- |
| See each agent's hooks, and who's listening | `agent-hooks status` |
| Print every event, and each session's state | `agent-hooks tail --sessions` |
| Check the whole round trip | `agent-hooks doctor` |
| Get a macOS notification when one needs you | `Examples/needs-you-notify.sh` |
| Take the hooks out again | `agent-hooks remove` |

`agent-hooks --help` lists every flag, and so does `--help` after any
command.

### From your own app

In Swift, add this package and use its `AgentHooks` library:

```swift
.package(url: "https://github.com/Mellow-Machines-Lab/AgentHooks.git", from: "1.0.1"),
// and in a target's dependencies:
.product(name: "AgentHooks", package: "AgentHooks"),
```

When your app uninstalls itself, `HookInstaller.uninstall(as:socket:)`
takes it out: its link, then the hooks, unless another app still
listens.

From any other language, listen on a Unix socket, link it into
`~/.agent-hooks/sockets/`, and read one JSON line per hook, as in step 2
above.

## Learn more

**[ARCHITECTURE.md](ARCHITECTURE.md)** has how it works in more depth,
every field an event carries, and the library's other pieces.
[CONTRIBUTING.md](CONTRIBUTING.md) says how to send a change, and
[SECURITY.md](SECURITY.md) how to report a security problem.

MIT-licensed ([LICENSE](LICENSE)).
