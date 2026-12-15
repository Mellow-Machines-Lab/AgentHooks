import Foundation

/// Installs, repairs and removes agent-hooks' entries:
/// Claude's in `~/.claude/settings.json`, Codex's in `~/.codex/hooks.json`.
///
/// Every entry it adds calls `agent-hook`, and that's how it recognises its
/// own, along with any older client an app names (`formerClients`), whose
/// entries it replaces. It never touches anyone else's hooks. Nothing is
/// written when nothing would change, so installing twice is the same as
/// once. One installed client serves every app listening (`HookSocket`).
public struct HookInstaller {
    /// Why a change was refused, in words for the person.
    public struct Refusal: LocalizedError, Equatable, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
        public var errorDescription: String? { description }
    }

    public enum Health: Equatable, Sendable {
        case notInstalled
        case installed
        /// Some of its entries are missing, old or point elsewhere.
        case outdated
        /// The file can't be read or isn't a JSON object, or Codex's
        /// `config.toml` can't be read; it's left alone.
        case unreadable(String)
        /// The `agent-hook` the entries call isn't there, so they'd drop every
        /// event. Nothing is installed or repaired until it is.
        case clientMissing
        /// Its entries are there, but the person turned the agent's hooks off
        /// in this file, so none run. It never turns them back on: repair
        /// skips them and installing Codex refuses.
        case hooksOff(String)
    }

    /// The hooks each agent gets, `Mapping`'s in its order,
    /// with a matcher where one is needed. Claude matches `Notification` on
    /// its type, so the matcher lists every type `Mapping` maps. A new
    /// order would make every install look outdated.
    static let events: [Agent: [(event: String, matcher: String?)]] = Dictionary(
        uniqueKeysWithValues: Agent.allCases.map { agent in (agent, Mapping.hooks(agent).map { ($0, matchers[agent]?[$0]) }) })
    /// Each agent's matchers, by hook.
    static let matchers: [Agent: [String: String]] = [
        .claude: ["Notification": Mapping.notificationTypes.joined(separator: "|")],
        .codex: ["SessionStart": "startup|resume|clear"],
    ]
    /// Seconds. `agent-hook` finishes in milliseconds and gives up after one.
    /// Codex allows no more than 3 for some hooks, and says so at every start.
    static let timeout = 3

    /// The client's name, which every entry runs.
    public static let client = "agent-hook"

    public let home: URL
    /// The `agent-hook` binary the entries call.
    public let hookPath: String
    /// What each entry passes after the agent's name: `--keep-text` keeps
    /// your prompt and the agent's last message.
    public let arguments: [String]
    /// Extra flags for a single agent. Changing a Codex command invalidates
    /// the user's review of it, even if the client would ignore the flag.
    private let extraArguments: [Agent: [String]]
    /// Commands an app's older hook client ran, as a program's name or a
    /// path's ending (`old-hook`, `/old-hook.sh`): entries that run them
    /// are its own too, and installing replaces them.
    public let formerClients: [String]

    public init(home: URL, hookPath: String, arguments: [String] = [], formerClients: [String] = [],
                extraArguments: [Agent: [String]] = [:]) {
        self.home = home
        self.hookPath = hookPath
        self.arguments = arguments
        self.formerClients = formerClients
        self.extraArguments = extraArguments
    }

    public func configURL(_ agent: Agent) -> URL {
        switch agent {
        case .claude: home.appendingPathComponent(".claude/settings.json")
        case .codex: home.appendingPathComponent(".codex/hooks.json")
        }
    }

    /// Whether the agent looks installed on this Mac.
    public func detected(_ agent: Agent) -> Bool {
        FileManager.default.fileExists(atPath: configURL(agent).deletingLastPathComponent().path)
    }

    /// Whether the `agent-hook` the entries call is in place.
    public var clientInPlace: Bool { FileManager.default.isExecutableFile(atPath: hookPath) }

    public func command(_ agent: Agent) -> String {
        (["\"\(hookPath)\"", agent.rawValue] + arguments + (extraArguments[agent] ?? [])).joined(separator: " ")
    }

    /// Whether an entry's command is one of ours: it runs `agent-hook`, or
    /// one of `formerClients`.
    public func isOurs(_ command: String) -> Bool {
        if formerClients.contains(where: { $0.hasPrefix("/") && command.contains($0) }) { return true }
        return ([Self.client] + formerClients.filter { !$0.hasPrefix("/") }).contains { name in
            let program = NSRegularExpression.escapedPattern(for: name)
            return command.range(of: #"(^|/)"# + program + #""?(\s|$)"#, options: .regularExpression) != nil
        }
    }

    // MARK: Reading

    public func health(_ agent: Agent) -> Health {
        let root: [String: Any]
        switch read(agent) {
        case .failure(let why): return .unreadable(why.description)
        case .success(let r): root = r
        }
        if agent == .codex, case .failure(let why) = codexConfig { return .unreadable(why.description) }
        guard clientInPlace else { return .clientMissing }
        let ours = ourGroups(in: root["hooks"] as? [String: Any] ?? [:])
        if ours.isEmpty { return .notInstalled }
        switch agent {
        case .claude where root["disableAllHooks"] as? Bool == true: return .hooksOff(configURL(agent).path)
        case .codex where Self.codexHooksOff(in: (try? codexConfig.get()) ?? ""): return .hooksOff(codexConfigURL.path)
        default: break
        }
        // The switch under its old name, which Codex warns about, is something to repair.
        if agent == .codex, Self.codexHooksUnderOldName(in: (try? codexConfig.get()) ?? "") { return .outdated }
        let fresh = installing(agent, into: [:])["hooks"] as? [String: Any] ?? [:]
        return NSDictionary(dictionary: ours).isEqual(to: fresh) ? .installed : .outdated
    }

    /// What installing adds, one line per hook, for an app to show before
    /// it installs, with the config file's path above it. For Codex it ends with the
    /// switch installing turns on in `config.toml`, unless it's already on,
    /// or with why nothing is added when that file can't be read or turns
    /// the hooks off.
    public func preview(_ agent: Agent) -> String {
        var text = Self.events[agent]!.map { "\($0.event)\($0.matcher.map { " (\($0))" } ?? "") → \(command(agent))" }
            .joined(separator: "\n")
        if agent == .codex {
            let config = codexConfig
            if case .failure(let why) = config { return text + "\n\nNothing is added: \(why)" }
            switch Result(catching: { try Self.enablingCodexHooks(in: config.get()) }) {
            case .success(nil): break
            case .success: text += "\n\nIn \(codexConfigURL.path), under [features]:\nhooks = true"
            case .failure(let why) where why as? Refusal == Self.codexHooksTurnedOff: text += "\n\nNothing is added: \(why)"
            case .failure(let why):
                let place = why as? Refusal == Self.inlineFeatures ? "inside features = { … }" : "under [features] (\(why))"
                text += "\n\nNothing is added until you put this in \(codexConfigURL.path), \(place):\nhooks = true"
            }
        }
        return text
    }

    // MARK: Changing

    /// Adds its entries, replacing any older ones. For Codex it also turns
    /// hooks on in `config.toml`, and writes nothing at all when it won't edit
    /// that file or the person turned the hooks off there. Refuses while
    /// `agent-hook` isn't in place.
    public func install(_ agent: Agent) throws {
        guard clientInPlace else { throw Refusal("there's no \(Self.client) at \(hookPath)") }
        let root = try read(agent).get()
        let config = agent == .codex ? try Self.enablingCodexHooks(in: codexConfig.get()) : nil
        try write(installing(agent, into: root), agent)
        if let config { try config.write(to: codexConfigURL.resolvingSymlinksInPath(), atomically: true, encoding: .utf8) }
    }

    /// Removes its entries, current and old, and nothing else. They're
    /// every app's: an app uninstalling itself removes them only once no
    /// other app is listed (`uninstall(as:socket:)`), or the others go
    /// deaf, since `repair` adds nothing for an agent that has none.
    public func remove(_ agent: Agent) throws {
        let root = try read(agent).get()
        try write(removing(from: root), agent)
    }

    /// What `uninstall(as:socket:)` took out, what it left for another
    /// app, and what it couldn't take out, in words for a log.
    public struct Uninstalled: Equatable, Sendable {
        public var removed: [String] = []
        public var kept: [String] = []
        public var problems: [String] = []
        public init() {}
    }

    /// Takes an app out, as its own uninstall does, in order: its listing
    /// `name`, when it's the link to its socket at `socket`
    /// (`HookSocket.unregister`); then, only when no other app is listed
    /// (`HookSocket.listed`), each agent's entries where it has some,
    /// while `agent-hook` is still there to recognise them, and the
    /// `agent-hook` they ran, with its folder once that's empty. The
    /// entries are every app's, so while another app is listed, open or
    /// closed, they stay, and so does the client they run, until that
    /// app's repair points them at its own. `copies` names the listings
    /// that are this app's own other copies, which hear its entries and
    /// so don't keep them: a listing doesn't say whose app it is, so only
    /// the app knows.
    public func uninstall(as name: String, socket: String, copies: (String) -> Bool = { _ in false },
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> Uninstalled {
        var result = Uninstalled()
        do {
            if try HookSocket.unregister(socket, as: name, environment: environment) { result.removed.append("the socket's listing") }
        } catch {
            result.problems.append("the socket's listing: \(error)")
        }
        let others = HookSocket.listed(environment: environment).filter { !copies($0) }
        guard others.isEmpty else {
            result.kept.append("the hooks and \(Self.client), for \(others.joined(separator: ", "))")
            return result
        }
        let fm = FileManager.default
        for agent in Agent.allCases {
            let ours: Bool = switch health(agent) {
            case .installed, .outdated, .hooksOff: true
            // Without the client its entries can't be told apart from
            // none: remove them anyway when the agent's file is there.
            case .clientMissing: fm.fileExists(atPath: configURL(agent).path)
            case .notInstalled, .unreadable: false
            }
            guard ours else { continue }
            do {
                try remove(agent)
                result.removed.append("\(agent.rawValue)'s hooks")
            } catch {
                result.problems.append("\(agent.rawValue)'s hooks: \(error)")
            }
        }
        let client = URL(fileURLWithPath: hookPath)
        guard fm.fileExists(atPath: client.path) else { return result }
        do {
            try fm.removeItem(at: client)
            result.removed.append(Self.client)
            let bin = client.deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: bin.path))?.isEmpty == true { try? fm.removeItem(at: bin) }
        } catch {
            result.problems.append("\(Self.client): \(error)")
        }
        return result
    }

    /// Brings back missing or outdated entries for agents that already have
    /// some of its own, as an app does at launch. Returns the agents it
    /// repaired; none while `agent-hook` isn't in place.
    @discardableResult
    public func repair() -> [Agent] {
        Agent.allCases.filter { agent in
            guard health(agent) == .outdated else { return false }
            return (try? install(agent)) != nil
        }
    }

    func installing(_ agent: Agent, into root: [String: Any]) -> [String: Any] {
        let entry: [String: Any] = ["type": "command", "command": command(agent), "timeout": Self.timeout]
        var fresh: [String: [[String: Any]]] = [:]
        for (event, matcher) in Self.events[agent]! {
            var group: [String: Any] = ["hooks": [entry]]
            if let matcher { group["matcher"] = matcher }
            fresh[event] = [group]
        }
        // Codex associates a reviewed definition with its group and entry
        // positions. A command-only repair must not move neighboring hooks.
        if agent == .codex, var existing = root["hooks"] as? [String: Any] {
            for event in fresh.keys {
                guard var groups = existing[event] as? [[String: Any]] else { continue }
                for index in groups.indices {
                    guard var entries = groups[index]["hooks"] as? [[String: Any]] else { continue }
                    for i in entries.indices where isOurs(entries[i]["command"] as? String ?? "") {
                        entries[i]["command"] = entry["command"]
                    }
                    groups[index]["hooks"] = entries
                }
                existing[event] = groups
            }
            if NSDictionary(dictionary: ourGroups(in: existing)).isEqual(to: fresh) {
                var updated = root
                updated["hooks"] = existing
                return updated
            }
        }
        var root = removing(from: root)
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, group) in fresh {
            hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + group
        }
        root["hooks"] = hooks
        return root
    }

    func removing(from root: [String: Any]) -> [String: Any] {
        guard var hooks = root["hooks"] as? [String: Any] else { return root }
        var removedAny = false
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            var kept: [[String: Any]] = []
            var changed = false
            for var group in groups {
                guard let entries = group["hooks"] as? [[String: Any]] else {
                    kept.append(group)
                    continue
                }
                let others = entries.filter { !isOurs($0["command"] as? String ?? "") }
                if others.count == entries.count {
                    kept.append(group)
                    continue
                }
                changed = true
                if !others.isEmpty {
                    group["hooks"] = others
                    kept.append(group)
                }
            }
            guard changed else { continue }
            removedAny = true
            hooks[event] = kept.isEmpty ? nil : kept
        }
        guard removedAny else { return root }
        var root = root
        root["hooks"] = hooks.isEmpty ? nil : hooks
        return root
    }

    /// Its entries by hook, each in a group of its own with its group's
    /// matcher, as a fresh install writes them. Where a group sits, and
    /// what else is in it, doesn't matter: the agent runs every hook.
    func ourGroups(in hooks: [String: Any]) -> [String: [[String: Any]]] {
        var ours: [String: [[String: Any]]] = [:]
        for (event, value) in hooks {
            for group in value as? [[String: Any]] ?? [] {
                for entry in group["hooks"] as? [[String: Any]] ?? [] where isOurs(entry["command"] as? String ?? "") {
                    var alone: [String: Any] = ["hooks": [entry]]
                    alone["matcher"] = group["matcher"]
                    ours[event, default: []].append(alone)
                }
            }
        }
        return ours
    }

    // MARK: Files

    /// Only a file that isn't there reads as empty. One that's there but
    /// can't be read is refused, so it's never replaced with our hooks.
    func read(_ agent: Agent) -> Result<[String: Any], Refusal> {
        let url = configURL(agent)
        let data: Data
        do { data = try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return .success([:]) } catch {
            return .failure(Refusal(error.localizedDescription))
        }
        if data.allSatisfy({ [0x20, 0x0A, 0x0D, 0x09].contains($0) }) { return .success([:]) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(Refusal("\(url.lastPathComponent) isn't a JSON object"))
        }
        return .success(object)
    }

    /// Writes through a symlink (a dotfiles setup) rather than replacing it.
    func write(_ root: [String: Any], _ agent: Agent) throws {
        let url = configURL(agent).resolvingSymlinksInPath()
        if case .success(let old) = read(agent), NSDictionary(dictionary: old).isEqual(to: root),
           FileManager.default.fileExists(atPath: url.path) || root.isEmpty { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    var codexConfigURL: URL { home.appendingPathComponent(".codex/config.toml") }

    /// `config.toml` as it is now; empty if it isn't there, and refused, as
    /// `read` does, if it's there but can't be read.
    var codexConfig: Result<String, Refusal> {
        do { return .success(try String(contentsOf: codexConfigURL, encoding: .utf8)) }
        catch CocoaError.fileReadNoSuchFile { return .success("") }
        catch { return .failure(Refusal(error.localizedDescription)) }
    }

    /// Codex runs hooks only with `hooks = true` under `[features]`, a key
    /// once named `codex_hooks`, which Codex still reads but warns about at
    /// every start. Installing turns it on if it's off and moves an old
    /// `codex_hooks = true` to the new name, and never removes it: other
    /// hooks may rely on it.
    ///
    /// `toml` with `hooks = true` in `features`, or nil if it's already
    /// there under that name. It finds the table however it's written
    /// (`[features]`, `[ features ] # note`, or top-level `features.x = …`
    /// keys) and never declares it, or the key, twice, which Codex refuses
    /// to load. It throws while the person has the hooks turned off there,
    /// which is never undone, and for a shape it won't edit (an inline
    /// `features = {…}` without the key), so the line is added by hand.
    static func enablingCodexHooks(in toml: String) throws -> String? {
        if codexHooksOff(in: toml) { throw codexHooksTurnedOff }
        var lines = toml.components(separatedBy: "\n")
        var section: String?  // nil at the top level
        var featuresAt: Int?
        var lastDotted: Int?
        var current: (at: Int, on: Bool, dotted: Bool)?  // `hooks`
        var old: (at: Int, dotted: Bool)?  // `codex_hooks`
        for (i, raw) in lines.enumerated() {
            let line = uncommented(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                section = line.filter { !$0.isWhitespace }
                if section == "[features]" { featuresAt = i }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].filter { !$0.isWhitespace }
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch (section, key) {
            case ("[features]", "hooks"), (nil, "features.hooks"):
                current = (i, value == "true", section == nil)
            case ("[features]", "codex_hooks"), (nil, "features.codex_hooks"):
                old = (i, section == nil)
            case (nil, "features"):
                if value.range(of: #"[{,]\s*(codex_)?hooks\s*=\s*true\s*[,}]"#, options: .regularExpression) != nil {
                    return nil
                }
                throw inlineFeatures
            case (nil, _) where key.hasPrefix("features."):
                lastDotted = i
            default:
                break
            }
        }
        let line = { (dotted: Bool) in dotted ? "features.hooks = true" : "hooks = true" }
        if let current {
            if current.on && old == nil { return nil }
            lines[current.at] = line(current.dotted)
            if let old { lines.remove(at: old.at) }
            return lines.joined(separator: "\n")
        }
        if let old {
            lines[old.at] = line(old.dotted)
            return lines.joined(separator: "\n")
        }
        switch (featuresAt, lastDotted) {
        case (.some, .some):
            throw Refusal("features is declared twice already")
        case (.some(let at), nil):
            lines.insert("hooks = true", at: at + 1)
            return lines.joined(separator: "\n")
        case (nil, .some(let at)):
            lines.insert("features.hooks = true", at: at + 1)
            return lines.joined(separator: "\n")
        case (nil, nil):
            var out = toml
            if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
            if !out.isEmpty { out += "\n" }
            return out + "[features]\nhooks = true\n"
        }
    }

    static let inlineFeatures = Refusal("features is an inline table")
    static let codexHooksTurnedOff = Refusal("Codex's hooks are turned off in config.toml")

    /// Whether `toml` turns Codex's hooks off: `hooks`, or its old name
    /// `codex_hooks`, set to false in `features`, however that's written.
    /// A file without either leaves them on.
    static func codexHooksOff(in toml: String) -> Bool {
        var section: String?  // nil at the top level
        for raw in toml.components(separatedBy: "\n") {
            let line = uncommented(raw).filter { !$0.isWhitespace }
            if line.hasPrefix("[") {
                section = line
            } else if section == "[features]", line == "hooks=false" || line == "codex_hooks=false" {
                return true
            } else if section == nil, line == "features.hooks=false" || line == "features.codex_hooks=false"
                        || line.range(of: #"^features=\{(.*,)?(codex_)?hooks=false[,}]"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    /// Whether `toml` has the switch as `codex_hooks` in a `features` table
    /// or key that installing can rename.
    static func codexHooksUnderOldName(in toml: String) -> Bool {
        var section: String?  // nil at the top level
        for raw in toml.components(separatedBy: "\n") {
            let line = uncommented(raw).filter { !$0.isWhitespace }
            if line.hasPrefix("[") {
                section = line
            } else if (section == "[features]" && line.hasPrefix("codex_hooks="))
                        || (section == nil && line.hasPrefix("features.codex_hooks=")) {
                return true
            }
        }
        return false
    }

    /// A TOML line without its `# comment`, leaving a `#` inside quotes.
    static func uncommented(_ line: String) -> Substring {
        var quote: Character?
        for i in line.indices {
            let ch = line[i]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" {
                return line[..<i]
            }
        }
        return line[...]
    }
}
