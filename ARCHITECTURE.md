# How agent-hooks works

Updated 2026-10-25. [README.md](README.md) is the short version. This is
the tour: how the hooks get installed, what happens each time one fires,
and how that becomes a list of sessions. The code and its tests have
every rule.

```mermaid
flowchart LR
    A["Claude Code / Codex"] -- "runs on every hook" --> K["agent-hook<br/><i>one JSON line, then exit 0</i>"]
    K --> S["every *.sock in<br/>~/.agent-hooks/sockets/"]
    S --> M["Mapping<br/><i>line → AgentEvent</i>"]
    M --> T["SessionTracker<br/><i>working · idle · needs you</i>"]
    T --> Y["your app"]
```

The sections follow that path, left to right.

## 1. Installing the hooks

`agent-hooks install` adds one entry for each hook it uses:

| File | What it adds |
| --- | --- |
| `~/.claude/settings.json` | An entry for each of Claude Code's 14 hooks |
| `~/.codex/hooks.json` | An entry for each of Codex's 9 hooks |
| `~/.codex/config.toml` | `hooks = true` under `[features]`, which Codex needs to run hooks at all. It was once `codex_hooks`, which Codex still reads but warns about at every start, so installing renames an old one, and `status` calls an install with it out of date |

Every entry runs the `agent-hook` sitting next to `agent-hooks`. So copy
both somewhere stable first, as the README does: if they stay in the
build folder, cleaning it breaks every hook. `--hook PATH` points the
entries at a client somewhere else.

An app can pass shared flags with `HookInstaller.arguments` and append
agent-specific flags with the initializer's `extraArguments`. Keep
`--context FILE` scoped to Claude. A Codex command change can require
a new review in Codex. A command-only repair keeps the existing group
and entry positions. The installer never grants trust. Its `installed`
status checks configuration only. Confirm delivery with a live hook.

**It leaves everything else alone.** It recognises its own entries by
the program they run, and never touches anyone else's hooks. A settings
file that's a symlink (a dotfiles setup) is written through, not
replaced, and nothing is written when nothing would change. Installing
twice is the same as installing once.

It does reformat the two JSON files: when it changes one, it writes the
whole file back pretty-printed, with its keys sorted. What's in them
stays the same, but the layout and key order may not.

**It knows when it's out of date.** `agent-hooks status` checks each
agent and reports one of:

| Health | Meaning |
| --- | --- |
| `installed` | The entries are exactly what a fresh install would write |
| `installed, keeping text` | The same, installed with `--keep-text` |
| `outdated: run agent-hooks install` | Some are missing or old, say after an update added a hook |
| `not installed` | None of its entries are there |
| `installed, but hooks are turned off in FILE` | Its entries are there, but you turned the agent's hooks off |
| `no agent-hook at the path given` | There's no `agent-hook` where the entries point |
| `unreadable: WHY` | The settings file is there but isn't valid, so it's left alone |
| `not found` | The agent's folder (`~/.claude` or `~/.codex`) isn't there |

An app can use the library's `HookInstaller` to **repair** outdated
entries every time it launches. Repair never installs for an agent that
had none, and never turns hooks back on that you turned off.

`agent-hooks remove` takes out exactly its own entries, and leaves two
things behind. `hooks = true` stays in `config.toml`, since other
hooks may rely on it. And a JSON file that held only its entries is
left as an empty `{}` rather than deleted. After any of these, restart
open agent sessions: they read their hooks at startup.

**The entries are every app's.** One client serves every app listening
(§3), so an app that uninstalls itself takes its own listing out of
the sockets folder first, and removes the entries only when
`HookSocket.listed` names no other app: an app listed by its link,
which stays while it's closed, or a socket something listens at now.
Removing them under another app would deafen it, and its repair would
never add them back, since repair doesn't install for an agent with
none. `HookInstaller.uninstall(as:socket:)` does all of it: the app's
listing (`HookSocket.unregister`, only the link to its own socket),
then, with no other app listed, each agent's entries and the
`agent-hook` they ran, and it says what it took out and what it left.
A listing doesn't say whose app it is, so an app with copies of its own
listed beside it, each hearing its entries, names them (`copies`) and
they don't keep the entries.

## 2. The hook client

Each time a hook fires, the agent runs `agent-hook claude` (or `codex`)
and pipes it the hook's JSON. The client then:

1. **Reads** up to 256 KB, and ignores the rest.
2. **Keeps** a few plain facts: which hook, which session, the folder,
   the tool. Each is cut to 200 characters. Without a hook name and a
   session, it sends nothing.
3. **Adds** the thread's name, as the agent's app shows it, which app
   the agent runs in, where in its terminal, and the agent's process
   (below).
4. **Sends** the result as one JSON line to every app listening, and
   exits.

It never answers for the agent: it never approves, blocks or changes a
call. The one thing it may print is an app's few words for the agent at a
session's start: with `--context FILE`, at Claude's `SessionStart`, the
file's text (at most 2 KB) as the hook's `additionalContext`, which
Claude Code adds to what the agent reads (`HookContext`). It always exits
cleanly, and within a second whatever happens. Each app
gets 50 ms to take the line, so a stuck listener can't hold it up.

### Your words stay put

By default the client sends plain facts: the hook's name, the session's
ID, the folder the agent works in, the tool's name, the permission mode,
the bundle ID of the app the agent runs in, its terminal tab, and the
agent's process ID and start time. Some
hooks add a few more, all listed under *Its fields* below: the tool
call's ID, which subagent, a command's topic and program, an edit's
size and file type, the to-do list's counts, an error's class. The one thing you or the
agent wrote that leaves by default is the thread's title, as its app
shows it, and that can sum up your prompt.

Install with `--keep-text` and more comes along: your prompt and the
agent's last message, up to 2,000 characters each, each tool call's
**glimpse** (below), and the name of any program a command runs, with
its subcommand. Whole commands, tool output, a to-do's words, error
text, file contents and transcripts never leave.

Codex's built-in `request_user_input_async` has two optional hook-line
fields. A successful `PostToolUse` carries `input_accepted` only when its
structured result says `accepted: true`. A `UserPromptSubmit` with the
complete `<send_user_message_question_reply>` envelope carries
`input_reply` only when every question item refers to that same call.
Both values are just the original `call_` ID, at most 128 ASCII bytes.
The client checks the reply before shortening prompts. Even with
`--keep-text`, a tagged reply, including a malformed one, sends no
question or answer. Neither field reports a permission decision.

Lines go only to Unix sockets in `~/.agent-hooks/sockets/`, a folder
only you can write to, and never over the network.

Commands still get a **topic**, worked out in memory and then
forgotten: `tests`, `build`, `deploy`, `docs`, or `inspect` for one that
only reads. A package script counts by its name up to a colon, so
`npm run test:unit` is `tests`. To teach it your own command shapes, add them to
`~/.agent-hooks/topics.json`:

```json
{
  "tests": [["just", "check"]],
  "build": [["./build.sh"]]
}
```

A shell call also gets its **program**, a word from a closed list of
about 420 developer programs (`Program`): the first command that does
something, after `cd`, `echo`, `export` and the wrappers the topic
skips, with the subcommand of the programs that have one (`grep`,
`git log`, `npm i`, `loop` for a `for` loop). A program not on the list
is `run`, so a script's name, which can say what your project is,
never leaves; nothing after the program does. To name your own, add
them to `~/.agent-hooks/words.json`:

```json
{"words": ["boopctl", "just"]}
```

With `--keep-text` there's no list to keep up: any program says its
name, unless it's shaped like a secret (below), and its subcommand when
its first operand is shaped like one, a lowercase word such as `test`,
`fw-test` or `db:migrate`. So `make -C internal test` is `make test`,
`./tools/boopctl sim` is `boopctl sim`, and `cat README.md` stays `cat`:
a program on the list with no subcommands keeps its operands to itself.

With `--keep-text` a tool call also gets a **glimpse** (`Glimpse`): up
to three short pieces of what it touched, picked by their shape alone,
with no list of programs. A path gives its last part (`Core.swift`), a
URL its host (`swift.org`), a pattern, quoted text or a script its
longest name of letters (`maxWordBytes`), and a plain word itself
(`HEAD..main`). It reads a command's operands, an edit's or a read's
files, a search's pattern and path, and a web fetch's host or a search's
words. It leaves out flags, variables, heredocs, what follows a flag
that may take a secret (`-H`, `-u`, `-p`, `--token`, `--api-key`…), the
words the program already says, and your user name. A piece leaves only
if it's 2 to 24 characters of letters, digits and `._+-` with a letter,
and isn't shaped like a key: a token's prefix (`sk-`, `ghp_`, `AKIA`…),
16 or more hex digits, or 16 or more characters in both cases with 3
digits, as random IDs are.

An edit gets its **file type**, its first file's extension (`swift`,
`md`), when it's eight letters or fewer.

Edits get a **size** the same way (`EditSize`): lines added and lines
removed, counted in memory, on `PreToolUse` (what the call will change)
and `PostToolUse` (what it changed). Claude's `Edit`, `MultiEdit` and
`Write` are counted from the result's `structuredPatch` when it has one,
else from the input: an edit's old and new text less the lines they
share at either end, a `Write`'s content all added. Codex's
`apply_patch` is counted from its patch's `+` and `-` lines. Only the
two numbers leave.

The agent's **to-do list** leaves as counts. Claude Code keeps it one
task at a time: each `TaskCreate` and `TaskUpdate` gives the task's ID
and its new status (`pending`, `in_progress`, `completed` or
`deleted`), read from the call's `PostToolUse`, so a call you deny
changes nothing. Claude's older `TodoWrite` and Codex's `update_plan`
send the whole list each time, read from the `PreToolUse`: how many
items are completed, of how many. Nothing of an item but its status
leaves, even with `--keep-text`.

### The agent's process

So an app can tell a session that's there from one that's gone (its
terminal closed, it crashed, its app quit) without a `SessionEnd`
(§5, *When a session ends*), the client finds the agent's process
(`AgentProcess`): it
walks up from its parent, at most 8 up, to Claude Code's `CLAUDE_PID`
when that's one of them, else to the first that isn't a shell (`sh`,
`bash`, `zsh`, `dash`, `fish`, `ksh`, `tcsh`, `csh`) or a wrapper that
runs a command for someone (`env`, `nice`, `nohup`, `timeout`,
`caffeinate`, `script`, `sudo`). Claude Code itself is `node`, `claude`,
or from its own installer its version (`2.1.304`), never one of those.
It sends the pid and the process's start time (`sysctl`'s
`p_starttime`), since a pid is reused once its process ends.
`agent-hooks tail --sessions` shows each session's `pid` and, while it
runs, its program (`process`), so a process taken for the agent that
isn't one shows.

### Remote Control

A Claude Code session the Claude app drives by Remote Control runs in a
terminal (`claude rc`), and its hooks have the terminal's bundle ID. But
`CLAUDE_CODE_ENVIRONMENT_KIND` is `bridge`, so the client names the
Claude app instead, and its `app_session` is the remote session's ID,
`session_…`, which the app's links open. That ID is in Claude Code's
record of the agent's process, `sessions/<pid>.json` in its config folder
(`$CLAUDE_CONFIG_DIR`, else `~/.claude`): the client reads only its
first 64 KB, and keeps only its `bridgeSessionId`, when it has its
shape, and the thread's name (below). It sends the ID only on the hooks
that start a session or a turn (`SessionStart`, `UserPromptSubmit`);
the tracker keeps the last one it was sent. Without it, the session
still opens in the Claude app, which is brought forward.

### A Claude project's thread

A project's thread that runs on this Mac is an ordinary Claude app
session, but you read and answer it in the project. The project sends its
messages as prompts that open with a `<wake>` tag naming the project and
the thread; the client keeps those two IDs as `app_thread`, checked
against their shapes, and `ThreadLink` opens the thread there. The tags
aren't documented: when they change, the session's own view opens instead.

### The thread's name

The `name` is the thread's title as its agent's app shows it. Neither
agent documents where it keeps titles, so the client tries a few places
in turn and takes the first that has one. A place it can't read, or
whose shape has changed, just gives nothing, and a thread with no title
found has no `name`; an app shows something else, like the project.

For Claude:

1. **The Claude app's**, for a session it runs: `title` in its record
   of the session,
   `~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/<id>.json`,
   where the ID is `CLAUDE_CODE_HOST_SESSION_ID` (`local_…`), when the
   record says it's that session. A Claude Code started from inside that
   session (`claude -p` run by a tool call) inherits the variable, so
   the ID counts only when the record's `cliSessionId` or
   `lastAssistantCliSessionId` is the hook's `session_id`, or it has
   neither; `app_session` follows the same rule.
2. **One you gave it**, by renaming the thread: the hook's own
   `session_title`, on `SessionStart` and `UserPromptSubmit`, else the
   last `custom-title` in its transcript.
3. **The one in Claude Code's record of the agent's process**
   (*Remote Control*, above), when the record says where it came from
   (`nameSource`) and it isn't one made from the folder (`derived`). By
   Remote Control the thread's title is the remote session's, which
   Claude Code puts there once it has it; until then there's none.
4. **The one Claude made up**, the last `ai-title` in its transcript.

For Codex, the last `thread_name` its index gives the thread
(`session_index.jsonl` in `$CODEX_HOME`, else `~/.codex`).

Every hook looks, so a title that arrives mid-turn shows at once. Only
the transcript costs much to read: a tool call's hooks read its last
256 KB, the others up to its last 4 MB. Of every file only the title
leaves.

### Which terminal tab

So an app can open the agent's own tab, not just its terminal, the
client reads a few more variables, and keeps each only when it has the
shape it should (`TerminalTab`):

| Variable | Kept as | Which terminal |
| --- | --- | --- |
| `TERM_PROGRAM` | `program` | Any: `iTerm.app`, `Apple_Terminal`, `ghostty`, `tmux`… |
| `ITERM_SESSION_ID` | `iterm_session`, the part after the colon: the session's `unique id` | iTerm2 |
| `TERM_SESSION_ID` | `term_session` | Terminal.app (iTerm2 sets it too) |
| `TMUX_PANE`, `TMUX` | `tmux_pane` (`%3`), `tmux_socket` (the server's socket) | tmux, in any terminal |
| none | `tty` (`/dev/ttys003`) | Any; Terminal.app's tabs are found by it |

The tty isn't in the environment. A hook's stdin, stdout and stderr are
pipes, and the hook has no controlling terminal of its own, but the
agent that runs it does: so the client walks up its parent processes to
the first with one (`sysctl`'s `e_tdev`), at most 8 up.

## 3. Any number of apps can listen

```mermaid
flowchart LR
    C["Claude Code / Codex"] -- runs --> K["agent-hook"]
    K --> S1["your-app.sock"]
    K --> S2["menubar-app.sock"]
    K --> S3["tail.sock"]
```

There's no background service. An app listens on a Unix socket of its
own and links it into `~/.agent-hooks/sockets/` once. The client sends
every line to every socket in that folder, so every app hears every
hook, and none of them needs to know about the others.

The folder is yours alone (0700). If anyone else can write to it, the
client sends nothing.

For tests, `$AGENT_HOOKS_DIR` moves the folder, and `$AGENT_HOOKS_SOCKET`
sends to one socket only.

## 4. Every hook becomes an event

Claude and Codex name their hooks differently and send different
fields. `Mapping` turns each into one **event** with a **kind** (what
it's about) and a **phase** (where that thing is):

| Hook | Claude Code | Codex | Becomes |
| --- | :---: | :---: | --- |
| `SessionStart` | ✓ | ✓ | `session` start |
| `PostCompact` | | ✓ | `session` start, its `source` `compact`, as Claude's `SessionStart` says after compacting |
| `UserPromptSubmit` | ✓ | ✓ | `turn` start |
| `PreToolUse` | ✓ | ✓ | `tool` start |
| `PermissionRequest` | ✓ | ✓ | `tool` wait, asking for `permission` |
| `Elicitation` | ✓ | | `tool` wait, asking for `input` |
| `Notification`, asking | ✓ | | `tool` wait (it repeats one of the two above) |
| `PostToolUse` | ✓ | ✓ | `tool` end |
| `PostToolUseFailure` | ✓ | | `tool` end, `failed` |
| `ElicitationResult` | ✓ | | `tool` end |
| `Stop` | ✓ | ✓ | `turn` end, `done` |
| `StopFailure` | ✓ | | `turn` end, `failed` |
| `Interrupt` (Esc, Stop) | ✓ from 2.1.335 | ✓ | `turn` end, `stopped` |
| An interrupted tool call (Esc) | ✓ | | `turn` end, `stopped` |
| `Notification`, idle at the prompt | ✓ | | `turn` end, `stopped` |
| `SubagentStart`, `SubagentStop` | ✓ | | `subagent` start, end |
| `SessionEnd` | ✓ | ✓ | `session` end |

### Its fields

An event carries only the facts its hook has. These are the names
`agent-hooks tail` prints, and the keys of `AgentEvent`'s `Codable`
form, so an app that keeps events as JSON reads them back with a plain
`JSONDecoder`:

| Field | Example | What it says |
| --- | --- | --- |
| `agent` | `claude` | Which agent: `claude` or `codex` |
| `session` | `s1` | Which session it came from |
| `kind` | `tool` | What it's about, from the table above |
| `phase` | `wait` | Where it is, from the table above |
| `hook` | `PermissionRequest` | The agent's own name for the hook |
| `at` | `1790755425280` | When, in milliseconds |
| `cwd` | `/Users/you/src/landing` | The folder the agent works in |
| `name` | `Fix the nav` | The thread's name, as the agent's app shows it |
| `app` | `com.mitchellh.ghostty` | The app the agent runs in, by bundle ID |
| `app_session` | `local_f0ed…` | The Claude app's own ID for the session: `local_…`, or by Remote Control the remote session's `session_…`, only on a session's or turn's start |
| `app_thread` | `chan_01BC…/cmsg_01BC…` | The Claude project thread the session answers in, on a prompt that came from one: its project and its first message |
| `terminal` | `{"program": "iTerm.app", "iterm_session": "6A3E…", "tty": "/dev/ttys003"}` | Where in a terminal the agent runs (*Which terminal tab*, above) |
| `mode` | `default` | Claude's permission mode: `default`, `plan`, `acceptEdits`… |
| `process` | `{"pid": 17881, "started": 1791706851309}` | The agent's process, and when it started, in milliseconds (*The agent's process*, above) |
| `subagent` | `a1b2…` | The Claude subagent it came from; none for the main agent |
| `subagent_type` | `Explore` | What kind of subagent |
| `source` | `startup` | On a `session` start: `startup`, `resume`, `clear` or `compact` |
| `prompt` | `fix the nav` | On a `turn` start: your prompt, only with `--keep-text`; never a notice the agent's harness typed for you, such as Claude Code's `<task-notification>` that a background command finished |
| `tool` | `Bash` | On a `tool` event: the tool |
| `tool_use_id` | `toolu_1` | On a `tool` start or end: which call |
| `topic` | `tests` | What a command is about, without the command |
| `program` | `git log` | On a shell call's `tool` start or end: its program, from a closed list, else `run`; with `--keep-text`, any program and its subcommand |
| `glimpse` | `Core.swift maxWordBytes` | On a `tool` start or end, only with `--keep-text`: up to three pieces of what it touched, a space between each |
| `job` | `Review the diff` | On the `tool` start or end that sends a helper, only with `--keep-text`: the few words its agent named the job with, never its prompt |
| `helper` | `a1b2c3` | On that call's end: the helper's `agent_id`, when the result has it |
| `file_type` | `swift` | On an edit's `tool` start or end: its first file's extension |
| `lines_added`, `lines_removed` | `12`, `3` | On an edit's `tool` start or end: its size in lines, never its text |
| `todo_id`, `todo_status` | `1`, `completed` | On a `tool` end: a task the agent created or updated, and its new status |
| `todos_done`, `todos_total` | `1`, `3` | On a `tool` start: the agent's whole to-do list, as counts |
| `asking` | `permission` | On a `tool` wait: `permission`, or `input` for a question |
| `requires_user_input` | `true` | Only a caller with a verified human-facing attention source sets this. Codex waits without it are permission candidates, not attention; its raw hook cannot verify it |
| `notice` | `permission_prompt` | When the event came from Claude's `Notification`, its type |
| `failed` | `false` | On a Claude `tool` end: whether the call failed |
| `error` | `rate_limit` | On a failure: the error as a short class, which the client works out, never its text: a turn's from `TurnError`, a call's from `ToolError` |
| `outcome` | `done` | On a `turn` end: `done`, `failed`, or `stopped` |
| `message` | `Fixed it.` | On a `turn` end: the agent's last message, only with `--keep-text` |

In Swift these are `AgentEvent`'s properties, in camel case. It adds
**`toolKind`**, worked out from `tool`, so you needn't learn every
agent's tool names: `shell`, `edit`, `read`, `search`, `web`,
`subagent`, `planning` (which includes the to-do tools), `mcp` or
`other`.

## 5. Events become sessions

`SessionTracker` follows the events and keeps one entry per session.
Each is **working**, **idle** or **needs you**, with its project and
workspace (from the folder's git repository, branch or worktree), its
running tool calls and its subagents, and its `turn`: when the turn
open started, and its number, counting your prompts since the tracker
first saw the session. An app that keeps more about each turn (what its
calls did, say) reads these and the tracker's `Change` for each event,
rather than keeping sessions of its own: then the two can't disagree.
`turn.callStart(for:)` finds a result's call before the tracker handles
it, for a result whose hook line lost its topic.

Each session also keeps the agent's process (`process`), and its to-do
list (`todos`: `done` and `total`). A whole list replaces it; a task is
kept by its ID until it's deleted, and one created once every task is
completed starts a new list. The list lasts from turn to turn, as the agent's
does, until a prompt finds it all done, and goes when the session ends. A subagent's whole list is its
own, and doesn't count.

Here's Claude asking to run the tests in a worktree, as
`agent-hooks tail --sessions` printed it, one line each. The tool call
starts, and the session is working; then Claude asks permission, and the
session needs you:

```json
{"agent":"claude","app":"com.mitchellh.ghostty","at":1791707045939,"cwd":"/Users/you/src/landing/.worktrees/fix-nav","hook":"PreToolUse","kind":"tool","mode":"default","phase":"start","process":{"pid":17881,"started":1791706851309},"session":"s1","terminal":{"program":"ghostty","tty":"/dev/ttys003"},"tool":"Bash","tool_use_id":"toolu_1","topic":"tests"}
{"at":1791707045939,"pid":17881,"process":"2.1.304","project":"landing","session":"claude/s1","state":"working","workspace":"fix-nav"}
{"agent":"claude","app":"com.mitchellh.ghostty","asking":"permission","at":1791707046252,"cwd":"/Users/you/src/landing/.worktrees/fix-nav","hook":"PermissionRequest","kind":"tool","mode":"default","phase":"wait","process":{"pid":17881,"started":1791706851309},"session":"s1","terminal":{"program":"ghostty","tty":"/dev/ttys003"},"tool":"Bash"}
{"asking":"permission","at":1791707046252,"pid":17881,"process":"2.1.304","project":"landing","session":"claude/s1","state":"needs_you","workspace":"fix-nav"}
```

### Why "needs you" is the hard part

It has to be right every time, and the hooks don't make that easy:

- **The same request can arrive twice.** Claude's `Notification`
  repeats a request its own hook already made.
- **Subagents ask alongside their parent**, so one session can have
  several requests open.
- **Codex checks permissions early.** Its permission hook fires before its automatic reviewer
  decides whether to ask you at all. The raw hook never counts as human
  attention, however long review or the approved tool takes. A caller must
  verify a human-facing request and set `requiresUserInput = true`; only
  then does its 2 s grace apply. Hook-only integrations have no Codex
  approval alerts until a verified attention source is connected.
- **A separate display can show a confirmed prompt.** A host that
  independently verifies an on-screen permission can call
  `permissionDisplay(for:since:)` once for that prompt. Pass a live
  session with no tracked wait. The copy uses the next request number
  and has no event reference. Keep it until the prompt disappears or a
  native wait takes precedence, including during grace. The tracker
  records no event and its session table stays unchanged. A raw
  permission hook alone is never evidence for this display.
- **Codex can work while waiting for an answer.** A successful
  `request_user_input_async` receipt paired with its active call immediately
  adds the call ID to that session's `inputRequests`. Unrelated tools,
  steering and compaction leave the wait in place. A structured reply removes
  only its own ID in the same session. The last reply releases the wait
  without starting a new turn. A terminal event closes outstanding questions
  without counting them as answered. If a verified permission overlaps,
  the first visible request stays up. Once it clears the other appears with
  its own request number and original timing. A question can show immediately
  during a permission's grace period. Only an accepted question's matching
  reply releases it, and that reply leaves any permission in place.
- **Project metadata is optional.** An app uses `Places(background: true)`
  so opening Git metadata in a blocked or unavailable folder never holds
  its listener or replay. The immediate fallback is a path-derived or
  cached name, and at most four background lookups can be outstanding.
- **Hooks arrive late.** Some land after their session has ended, and
  mustn't bring it back.
- **Permission hooks lack a direct answer.** Later events tell the tracker
  whether a verified permission request has ended. When both events have
  call IDs, a result for another call cannot clear the request, even for the
  same tool. Without an ID the tracker falls back to the tool name. A
  single ambiguous result cannot clear multiple Codex requests.
- **Nothing reports a session gone.** Close its terminal, archive it in
  its app, or `/clear` it, and the `SessionEnd` may never come. While
  the process runs, a request waits however long it's silent, up to a
  day. A Mac that slept needs nothing special: the next check sees.
  *When a session ends*, below, has the rules.
- **A turn's end can be lost.** The client gives each app 50 ms and
  never retries, and an interrupt may send no hook at all. So a turn
  silent an hour isn't working, whatever its process: a turn sends a
  hook at every tool call, and no call runs that long in silence
  (Claude's commands time out at 10 minutes). Only waiting lasts as
  long as the agent does.

### When a session ends

A session ends with its `SessionEnd`, and, since that can be lost or
never sent, when the tracker can tell it's gone. Every 5 s it checks
each session silent that long, by how its kind of session lasts
(`Lifetime`, a case for each agent):

| Where it runs | Its process ends | Archived in its app | A newer thread starts in its process |
| --- | --- | --- | --- |
| Claude Code in a terminal | ends | | ends, once idle |
| Claude Code by Remote Control | ends (archiving it on claude.ai ends its process) | | ends, once idle |
| The Claude app's own thread (`local_…`) | stops waiting and working, and stays, idle | ends, once idle | |
| The Codex CLI | ends | ends, once idle | ends, once idle |
| The Codex app, whose one server runs every thread | ends | ends, once idle | |

- **Its process ends.** A thread in the Claude app outlives its
  process: the app starts it again when you open it. So there, its
  request clears and its turn stops, and the tracker says so
  (`agentGone`); `agent-hooks tail --sessions` marks the session's
  `idle` line `"agent_gone":true`. It ends once its process is gone and
  the app keeps no record of it either (you deleted it).
- **Archived in its app** (`ThreadArchive`): the Claude app's record of
  the session says `isArchived`; Codex moves an archived thread's
  rollout into `archived_sessions/` in its home. Only the one fact is
  read, and a record that can't be read, or has lost its shape, says
  the thread is open. A session that waits or works is running,
  whatever its app says, so it ends once idle.
- **A newer thread starts in its process**, one that runs one thread
  at a time: `/clear`, or `/resume` of another, whose `SessionEnd` was
  lost. The newest to start is the one it runs; an idle session that
  started before it ends. Not the Codex app's server, nor a Claude app
  thread.

The tracker says why each ended (`sessionGone`: `process`, `archived`
or `replaced`), and `agent-hooks tail --sessions` puts it on the
session's `gone` line (`"why":"archived"`). A session that ended this
way is gone as if its `SessionEnd` had come: its late hooks don't bring
it back, and its next start or prompt does. When nothing can tell, an
app can end one by hand (`end(_:at:)`, say for a row you put away), to
the same effect.

Any session is forgotten after a silent day, one waiting on you
included, so the table is what the last day of events rebuilds, as an
app that reads a day back at launch does. A session with no process to
check (from an older hook client) stops needing you after 10 silent
minutes, whatever happened; the tracker says so (the request expired),
and `agent-hooks tail --sessions` marks that line `"expired":true`.

## The command line

| Command | What it does |
| --- | --- |
| `agent-hooks install [claude\|codex] [--keep-text] [--hook PATH]` | Adds the hooks for the agent named, or every one found |
| `agent-hooks remove [claude\|codex]` | Takes its entries out, leaving `hooks = true` on |
| `agent-hooks status [--hook PATH]` | Each agent's health, and the apps listening |
| `agent-hooks tail [--sessions] [--name NAME]` | Prints every event, and with `--sessions` each session's state as it changes |
| `agent-hooks doctor [--hook PATH]` | `status`, then a made-up hook through the client, to check it works |

`--home DIR` points `install`, `remove`, `status` and `doctor` at
another home folder (the default is `$HOME`). `--hook PATH` is the
`agent-hook` that `install` writes into the entries, and that `status`
and `doctor` check (the default is the one next to `agent-hooks`).
`--help` after any command prints them all.

Two examples to steal:

- [Examples/watch.sh](Examples/watch.sh): your agents at a glance, in
  colour (the README's GIF).
- [Examples/needs-you-notify.sh](Examples/needs-you-notify.sh): a macOS
  notification each time an agent needs you.

## The library

Add it to your `Package.swift`:

```swift
.package(url: "https://github.com/Mellow-Machines-Lab/AgentHooks.git", from: "1.0.1"),
// and in a target's dependencies:
.product(name: "AgentHooks", package: "AgentHooks"),
```

Three pieces do the work:

- `HookServer` listens on a socket.
- `Mapping.event(from:)` turns each line into an `AgentEvent`.
- `SessionTracker` keeps the sessions. Touch it from one queue, and call
  `advance(to:)` about once a second so its timers run. It returns what
  the timers did that the table can't show: each session that ended
  with no `SessionEnd`, and why (`sessionGone`), each Claude app thread
  that stopped because its agent is gone (`agentGone`), and each
  request that expired (`requestExpired`). An app that folds only a log
  it reads back passes `isRunning` and `archive` that say every process
  runs and every thread is open, and records what the live tracker
  said instead.
  `handle` runs the timers due by its event's time
  too, so to hear those, call `advance(to: event.at, sparing: event.key)`
  first.

This prints each time an agent starts waiting on you, and each time one
ends without its `SessionEnd`, stops because its agent quit, or has a
request nobody answered expire:

```swift
import AgentHooks
import Foundation

/// Prints each time an agent session starts waiting on you.
final class Watcher: @unchecked Sendable {
    let queue = DispatchQueue(label: "watcher")  // the tracker's one queue
    let tracker = SessionTracker()
    var waiting: Set<String> = []
    var keep: [Any] = []

    func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    func start(socket: String) throws {
        let server = HookServer(path: socket) { [self] line in
            queue.async { [self] in
                guard let event = Mapping.event(from: line, receivedAt: now()) else { return }
                let timers = tracker.advance(to: event.at, sparing: event.key)
                tracker.handle(event)
                report(timers)
            }
        }
        try server.start()
        try HookSocket.register(socket, as: "needs-you")  // agent-hook now sends here too
        // The timers: Codex's 2 s grace, the check that agents still run.
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now() + 1, repeating: 1)
        tick.setEventHandler { [self] in
            report(tracker.advance(to: now()))
        }
        tick.resume()
        keep = [server, tick]
    }

    func report(_ timers: [String: SessionTracker.Change]) {
        for (key, change) in timers.sorted(by: { $0.key < $1.key }) {
            switch change {
            case .sessionGone(let why): print("\(key) ended: \(why.rawValue)")
            case .agentGone: print("\(key) stopped: its agent quit")
            case .requestExpired: print("\(key) stopped waiting: nobody answered in 10 minutes")
            default: break
            }
        }
        let asking = tracker.grouped(at: now()).waiting
        for s in asking where !waiting.contains(s.key) {
            let what = s.asking == .input ? "has a question" : "wants permission"
            print("\(s.agent.displayName) in \(s.name ?? s.project) \(what)")
        }
        waiting = Set(asking.map(\.key))
    }
}

let watcher = Watcher()
try watcher.start(socket: NSTemporaryDirectory() + "needs-you.sock")
dispatchMain()
```

The library has a few more pieces for apps:

- `HookInstaller` installs, checks and repairs the hooks, from your
  own app, and takes your app out again (`uninstall(as:socket:)`, §1).
- `Place` and `Places` name a folder's project and workspace.
- `ThreadLink` opens a session's thread where it runs: in the Claude or
  Codex app by a link (a Remote Control session's by its remote
  session, `claude://code/session_…`); in iTerm2 (by the session's `unique id`, else its
  tty) or Terminal.app (by the tab's tty) with an AppleScript run by
  `osascript`; in tmux by selecting its pane (`tmux select-window`,
  `select-pane`) and bringing the terminal forward; otherwise by
  bringing the agent's app forward, as it also does when a script finds
  no tab. Each id is checked against its shape again before it goes into
  a script or a command. The first time your app scripts iTerm2 or
  Terminal.app, macOS asks you to allow it (System Settings, Privacy &
  Security, Automation), and an app needs `NSAppleEventsUsageDescription`
  in its `Info.plist` for macOS to ask at all.

## Good to know

- **Some of it reads undocumented internals**: the thread's name
  (*The thread's name*, above), which app the
  agent runs in, its terminal tab, a Remote Control session's ID
  (Claude Code's `sessions/<pid>.json`), whether a thread is archived
  (*When a session ends*, above), the shape of Claude's edit
  results, its task tools and Codex's `PostToolUse` and `update_plan`
  input (none yet recorded), and what Claude's idle notification means. An agent
  update can break these. If one does, the name goes missing or the
  thread doesn't open, or an archived thread lasts until its process
  ends or a silent day passes, but the events still come.
- **Hooks can't see everything.** Claude can keep "needs you" up until
  the approved command finishes. A Codex permission hook comes before
  review. Only a verified request can start its grace period. A long
  command or a slow review alone never raises Codex attention.
- **Apps share one set of entries.** Apps that install hooks must agree
  on the client's path and on `--keep-text`, or each one's repair undoes
  the other's, and an app that uninstalls itself leaves them while
  another is listed (§1).
- **Tested against** Claude Code 2.1.263 and Codex CLI 0.153.4
  ([the fixtures](Tests/AgentHooksTests/Fixtures/VERSIONS.md)). macOS
  only.

## Development

```sh
swift test --scratch-path .build/tests
```

The tests use Swift Testing, and the recorded hooks are in
`Tests/AgentHooksTests/Fixtures/`. The package depends on nothing but
Foundation, and on nothing outside this folder. The README's GIF is a
real run of `Examples/watch.sh`. [CONTRIBUTING.md](CONTRIBUTING.md) says
how to send a change.
