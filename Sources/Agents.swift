import AppKit

/// Claude Code and Codex sessions, fed by command hooks through a local unix socket, and the threads of T3 Code
/// (T3Code.swift). Permission requests can be answered from the notch; unanswered ones fall back to the terminal.
final class AgentHub: ObservableObject {
    enum Status: String, Codable { case idle, working, waiting, attention, done }
    enum Indicator { case working, waiting }

    /// One conversation with an agent: a session known from its hooks, or a thread of T3 Code whatever agent works in it.
    struct Session: Identifiable, Codable, Equatable {
        /// "claude:<session id>", or "t3:<thread id>" for a thread of T3 Code.
        var id: String
        var provider: Provider
        var cwd: String
        var status: Status
        var tool: String?
        var updated: Date
        var pid: Int32
        var turnStarted: Date?
        /// What you asked for in this turn (first line of the prompt).
        var prompt: String?
        /// What the agent does right now, e.g. "Edit · Views.swift" or "Bash · npm test".
        var action: String?
        /// Its last answer, kept after the turn ends.
        var lastMessage: String?
        /// The same answer whole, as the agent wrote it (markdown), for the Agents feed.
        var reply: String?
        /// How long the last finished turn ran.
        var took: TimeInterval?
        /// Text of the last Notification hook ("Claude is waiting for your input"), or a thread's question.
        var note: String?
        var toolCount = 0
        /// File names edited in this turn, in order.
        var edited: [String] = []
        /// Shell commands of this turn worth reporting (tests, git), by tool_use_id, until their result comes.
        var pendingChecks: [String: String] = [:]
        /// Result of the last test run in this turn; nil when no tests ran (or the result is unknown).
        var testsPassed: Bool?
        var committed = false
        var pushed = false
        var branch: String?
        /// Where the agent runs: terminal app, herdr workspace / tab, tmux pane (from its environment).
        var terminal: [String: String]?

        // Not saved: the next hook or T3 Code brings it again.
        /// T3 Code's title of the thread and the name of its project.
        var title: String?, projectName: String?
        var model: String?, effort: String?
        /// How full the agent's context is, 0…1.
        var context: Double?
        /// The tool call under way, else the last one of the turn.
        var step: Step?
        /// The same by the hooks alone: `step` may be a call that only T3 Code's database knows.
        var hookStep: Step?
        var helpers: [Helper] = []
        var background: [Background] = []
        var plan: Plan?
        /// What it said last, also in the middle of a turn.
        var said: String?
        /// The answers a thread's question offers.
        var choices: [String] = []
        /// Why the turn broke off.
        var failure: String?
        /// The turn is over, but agents it started still work.
        var holding = false
        /// Its last hook event; nil: known from T3 Code only.
        var heard: Date?
        /// Which turn of a thread the facts belong to (its start by T3 Code).
        var turn: Date?

        enum CodingKeys: String, CodingKey {
            case id, provider, cwd, status, tool, updated, pid, turnStarted, prompt, action, lastMessage, reply, took, note
            case toolCount, edited, pendingChecks, testsPassed, committed, pushed, branch, terminal
        }

        static func key(thread: String) -> String { "t3:" + thread }
        /// The thread's id in T3 Code; nil for a session in a terminal.
        var thread: String? { id.hasPrefix("t3:") ? String(id.dropFirst(3)) : nil }
        var project: String { projectName ?? (cwd.isEmpty ? provider.title : (cwd as NSString).lastPathComponent) }
        var isLive: Bool { status == .working || status == .waiting || status == .attention }

        /// A new request of the person: everything of the turn before goes.
        mutating func begin(_ prompt: String?, at now: Date) {
            (status, holding, turnStarted, self.prompt) = (.working, false, now, prompt)
            (tool, action, step, hookStep, plan) = (nil, nil, nil, nil, nil)
            (said, lastMessage, reply, took, note, failure) = (nil, nil, nil, nil, nil, nil)
            helpers.removeAll { !$0.isLive }
            forgetFacts()
        }

        /// A hook told that a call ended; `id` nil: whichever ran.
        mutating func endStep(_ id: String?, at now: Date) {
            if let open = step, open.ended == nil, id == nil || open.id == id { step?.ended = now }
            if let open = hookStep, open.ended == nil, id == nil || open.id == id { hookStep?.ended = now }
        }

        /// The agents it waits for tell of every call. Silent for this long they are gone, and nobody said so.
        mutating func stopWaiting(at now: Date) {
            for i in helpers.indices where helpers[i].isLive { helpers[i].end(.stopped, at: updated) }
            took = turnStarted.map { updated.timeIntervalSince($0) }
            (status, holding, turnStarted, updated) = (.done, false, nil, now)   // its answer stays as long as any other
        }

        mutating func forgetFacts() {
            (toolCount, edited, pendingChecks, testsPassed, committed, pushed) = (0, [], [:], nil, false, false)
        }

        mutating func answered(_ words: String) {
            let markdown = words.trimmingCharacters(in: .whitespacesAndNewlines), line = AgentHub.plain(markdown)
            lastMessage = line.isEmpty ? nil : String(line.prefix(220))
            reply = markdown.isEmpty ? nil : String(markdown.prefix(12_000))
        }

        /// What a finished call did, for `facts`.
        mutating func add(_ outcome: Outcome) {
            switch outcome {
            case .file(let path, _, _, _, _): edit((path as NSString).lastPathComponent)
            case .tests(_, _, let ok, _): testsPassed = ok
            case .commit: committed = true
            case .push: pushed = true
            case .failed: break
            }
        }

        mutating func edit(_ name: String) { if !edited.contains(name) { edited.append(name) } }
    }

    struct Permission: Identifiable {
        let id = UUID()
        var sessionKey: String
        let provider: Provider
        /// The subagent or the delegated task that asks; nil: the main agent.
        var agent: String?
        let tool: String
        let summary: String
        let project: String
        let suggestions: Any?
        /// The tool's input as Claude sent it; questions and plans are rendered from it.
        let input: [String: Any]
        let fd: Int32
        let created = Date()
    }

    @Published private(set) var sessions: [Session] = [] { didSet { scheduleSave() } }
    @Published private(set) var permissions: [Permission] = []

    /// What the agents changed, for the Agents feed (AgentChanges.swift). Newest first, at most 40 per session. Memory only.
    @Published private(set) var changes: [Change] = []
    /// Tool inputs by `tool_use_id` until the call finishes, for agents whose PostToolUse has no `tool_input`.
    private var pendingInputs: [String: (tool: String, input: [String: Any])] = [:]
    /// False when neither Claude Code nor Codex calls Nook's hook yet.
    @Published private(set) var hooksInstalled = true

    static let socketPath = supportDir.appendingPathComponent("agent.sock").path
    static let tokenURL = supportDir.appendingPathComponent("agent.token")
    static let hookURL = supportDir.appendingPathComponent("agent-hook.sh")
    static let sessionsURL = supportDir.appendingPathComponent("sessions.json")
    static let permissionTimeout: TimeInterval = 110

    private var token = ""
    /// Commands from the `Nook` command line (tabs, timer, prompter), set by the app delegate.
    var onShow: ((String) -> Void)?
    private var onPermission: (() -> Void)?
    private var onDone: ((Island) -> Void)?
    private var timer: Timer?
    private var saveWork: DispatchWorkItem?
    private let io = DispatchQueue(label: "nook.agents")
    private var branchChecked = Set<String>()
    private var saved: [Session] = []

    /// The last reading of T3 Code, when it began, and whether T3 Code runs.
    private var t3 = T3Code.Snapshot(), t3Read = Date.distantPast, t3Live = false
    /// Threads of T3 Code whose agents report through hooks, by their last event.
    private(set) var heardThreads: [String: Date] = [:]
    /// Subagents by their id in the hooks: what kind they are and their last call, with the words the agent gave it.
    private var kinds: [String: String] = [:], helperSteps: [String: Step] = [:]
    /// When a session's last card was shown: its question needs no second drop.
    private var asked: [String: Date] = [:]
    /// A thread nobody knew sent its first event.
    var onThread: (() -> Void)?
    /// The question of a thread has its answer: the drop about it is out of date.
    var onAnswered: ((String) -> Void)?
    /// Threads with a drop about their question.
    private var questions: Set<String> = []

    var indicator: Indicator? {
        if !permissions.isEmpty || sessions.contains(where: { $0.thread != nil && $0.status == .attention }) { return .waiting }
        if sessions.contains(where: { $0.status == .working }) { return .working }
        return nil
    }

    /// The collapsed notch's letters: projects at work, at most two, the one that acted last at the end. A thread that
    /// waits for you in T3 Code stands alone.
    var workingProjects: [String] {
        if let asks = sessions.first(where: { $0.thread != nil && $0.status == .attention }) { return [asks.project] }
        var seen = Set<String>()
        let latest = sessions.filter { $0.status == .working }.sorted { $0.updated > $1.updated }
            .filter { seen.insert($0.project).inserted }.prefix(2)
        return latest.reversed().map(\.project)
    }

    func start(onPermission: @escaping () -> Void, onDone: @escaping (Island) -> Void) {
        self.onPermission = onPermission
        self.onDone = onDone
        signal(SIGPIPE, SIG_IGN)
        token = Self.loadToken()
        Self.writeHookScript()
        Self.writeShellScript()
        listen()
        restore()
        autoConnect()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.prune() }
    }

    // MARK: Persistence

    /// Sessions survive a restart of Nook: agents keep running, and their next hook may come much later.
    private func restore() {
        io.async { [weak self] in
            guard let data = try? Data(contentsOf: Self.sessionsURL),
                  let saved = try? JSONDecoder().decode([Session].self, from: data) else { return }
            let now = Date()
            let alive = saved.compactMap { session -> Session? in
                guard now.timeIntervalSince(session.updated) < 6 * 3600 else { return nil }
                if session.pid > 1 && !Self.isAgent(session.pid) { return nil }
                var session = session
                // The pending request died with the old process; the terminal asks instead.
                if session.status == .waiting { session.status = .attention }
                if session.status == .attention, Self.isIdleNote(session.note ?? "") { session.status = .done; session.note = nil }
                return session
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for session in alive where !self.sessions.contains(where: { $0.id == session.id }) {
                    self.sessions.append(session)
                    if session.pid > 1 { self.lookUpTerminal(for: session.id, pid: session.pid) }
                }
            }
        }
    }

    private func scheduleSave() {
        // T3 Code keeps its threads itself, and they change every second.
        let snapshot = sessions.filter { $0.thread == nil }
        guard snapshot != saved else { return }
        saved = snapshot
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.io.async {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? data.write(to: Self.sessionsURL, options: [.atomic])
                // Prompts and replies are private: owner-only, like clipboard.json.
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.sessionsURL.path)
            }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Agents Nook can connect: the folder that shows the agent is installed, and its hooks file.
    private static let agentConfigs = [(dir: ".claude", file: ".claude/settings.json", provider: "claude"),
                                       (dir: ".codex", file: ".codex/hooks.json", provider: "codex")]

    /// On a new Mac (or when an agent is installed later) Nook connects Claude Code and Codex by itself,
    /// once per agent: no trip to the menu, and hooks the person removed on purpose stay removed.
    private func autoConnect() {
        io.async { [weak self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            var done = Settings.hooksAutoConnected
            // Connected before: a newer Nook may need more events. Only while Nook's hook is still there
            // (hooks the person removed on purpose stay removed).
            for agent in Self.agentConfigs where done.contains(agent.provider) {
                let url = home.appendingPathComponent(agent.file)
                if (try? String(contentsOf: url, encoding: .utf8))?.contains(Self.hookURL.path) == true,
                   Self.lacksEvents(url, provider: agent.provider) {
                    do { try Self.patch(url, provider: agent.provider) } catch {
                        NSLog("Nook: could not update \(agent.provider) hooks: \(error.localizedDescription)")
                    }
                }
            }
            for agent in Self.agentConfigs where !done.contains(agent.provider) {
                guard FileManager.default.fileExists(atPath: home.appendingPathComponent(agent.dir).path) else { continue }
                let url = home.appendingPathComponent(agent.file)
                do {
                    if (try? String(contentsOf: url, encoding: .utf8))?.contains(Self.hookURL.path) != true {
                        try Self.patch(url, provider: agent.provider)
                    }
                    if agent.provider == "codex" { try Self.enableCodexHooks() }
                    done.insert(agent.provider)
                } catch {
                    NSLog("Nook: could not connect \(agent.provider): \(error.localizedDescription)")
                }
            }
            Settings.hooksAutoConnected = done
            self?.checkHooks()
        }
    }

    func checkHooks() {
        io.async { [weak self] in
            let home = FileManager.default.homeDirectoryForCurrentUser
            let installed = Self.agentConfigs.map(\.file).contains { file in
                (try? String(contentsOf: home.appendingPathComponent(file), encoding: .utf8))?.contains(Self.hookURL.path) == true
            }
            DispatchQueue.main.async { self?.hooksInstalled = installed }
        }
    }

    // MARK: Socket server

    private func listen() {
        let path = Self.socketPath
        unlink(path)
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(buffer.count - 1))) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { close(server); return }
        chmod(path, 0o600)
        Darwin.listen(server, 32)
        // At most 32 readers at once; a flood of idle connections is dropped instead of exhausting threads.
        let slots = DispatchSemaphore(value: 32)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(server, nil, nil)
                guard client >= 0 else { usleep(100_000); continue }
                guard slots.wait(timeout: .now()) == .success else { close(client); continue }
                Thread.detachNewThread { self?.read(client); slots.signal() }
            }
        }
    }

    private func read(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        let started = Date()
        while data.count < 8_000_000 && Date().timeIntervalSince(started) < 10 {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if buffer[n - 1] == UInt8(ascii: "\n") { break }
        }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["token"] as? String == token,
              let event = message["event"] as? String else { close(fd); return }
        if event == "Show" {
            // `Nook --show …`, `--timer …`, `--prompt`: authenticated, unlike a broadcast notification.
            let name = message["name"] as? String ?? "home"
            if name.hasPrefix("dictate:") {
                // Never from a process an agent started: it would switch the microphone on and get what the
                // person says typed into its own terminal.
                var peer: pid_t = 0
                var length = socklen_t(MemoryLayout<pid_t>.size)
                let known = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0
                close(fd)
                guard known, !Self.runsUnderAgent(peer) else { return }
                DispatchQueue.main.async { self.onShow?(name) }
                return
            }
            close(fd)
            DispatchQueue.main.async { self.onShow?(name) }
            return
        }
        if event == "Answer" {
            // `Nook --answer allow|always|deny|terminal`, authenticated like the hooks. Never from a process an
            // agent started: an agent could otherwise approve its own request with `Nook --answer always`.
            var peer: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            let known = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0
            close(fd)
            guard known, !Self.runsUnderAgent(peer) else { return }
            let decision: Decision? = switch message["decision"] as? String {
            case "allow": .allow
            case "always": .always
            case "deny": .deny
            default: nil
            }
            DispatchQueue.main.async { if let oldest = self.permissions.first { self.answer(oldest.id, with: decision) } }
            return
        }
        if message["provider"] as? String == "shell" {
            close(fd)
            if event == "CommandDone", let raw = message["raw"] as? [String: Any] {
                DispatchQueue.main.async { self.commandDone(raw) }
            }
            return
        }
        let provider: Provider = message["provider"] as? String == "codex" ? .codex : .claude
        let pid = Self.agentProcess(from: (message["pid"] as? NSNumber)?.int32Value ?? 0)
        let raw = message["raw"] as? [String: Any] ?? [:]
        if event != "PermissionRequest" { close(fd) }
        let thread = Self.thread(of: pid), call = Self.call(of: raw)
        DispatchQueue.main.async {
            self.receive(event: event, provider: provider, pid: pid, raw: raw, thread: thread, call: call, fd: fd)
        }
    }

    /// The thread of T3 Code an agent process works for. A process below it (`claude -p` from a tool call) inherits the
    /// variable but is a session of its own, so T3 Code's server has to be the parent.
    private static func thread(of pid: Int32) -> String? {
        guard pid > 1, let thread = environment(of: pid)["T3CODE_THREAD_ID"], !thread.isEmpty else { return nil }
        let server = T3Code.serverID()
        return server > 0 && process(pid)?.kp_eproc.e_ppid == server ? thread : nil
    }

    static func process(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        return sysctl(&mib, 4, &info, &size, nil, 0) == 0 && size > 0 ? info : nil
    }

    /// The tool call that started the subagent an event comes from: Claude Code writes it next to the subagent's transcript.
    private static func call(of raw: [String: Any]) -> String? {
        guard let agent = raw["agent_id"] as? String, !agent.isEmpty, !agent.contains("/"),
              let path = raw["transcript_path"] as? String, path.hasSuffix(".jsonl"),
              let text = smallFile(URL(fileURLWithPath: "\(path.dropLast(6))/subagents/agent-\(agent).meta.json")),
              let meta = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return meta["toolUseId"] as? String
    }

    // MARK: Events

    private func receive(event: String, provider: Provider, pid: Int32, raw: [String: Any], thread: String?, call: String?, fd: Int32) {
        let now = Date()
        var key = "\(provider.rawValue):\(raw["session_id"] as? String ?? "pid-\(pid)")"
        // Who acts: a subagent, the agent of a delegated task, or (nil) the main agent.
        var agent = (raw["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if Settings.t3Code, let thread = t3.natives[key] ?? thread {
            // The end of a process says nothing about the thread: the turn that goes on may have another agent, without hooks.
            if event != "SessionEnd" { heardThreads[thread] = now }
            let root = t3.parents[thread]
            if root != nil { agent = agent ?? thread }
            key = Session.key(thread: root ?? thread)
        }
        if event == "SessionEnd" { return end(key, agent: agent, pid: pid) }

        let known = sessions.first { $0.id == key }
        let cwd = raw["cwd"] as? String ?? ""
        var s = known ?? Session(id: key, provider: provider, cwd: cwd, status: .idle, updated: now, pid: 0)
        let silent = now.timeIntervalSince(s.heard ?? .distantPast)
        s.updated = now
        if agent == nil {
            (s.heard, s.provider) = (now, provider)
            if !cwd.isEmpty && (s.cwd != cwd || !branchChecked.contains(cwd)) {
                s.cwd = cwd
                lookUpBranch(for: key, cwd: cwd)
            }
            if pid > 1 && (s.pid != pid || s.terminal == nil) {
                s.pid = pid
                lookUpTerminal(for: key, pid: pid)
            }
            if let model = raw["model"] as? String, !model.isEmpty { s.model = Self.modelName(model) }
            if let effort = (raw["effort"] as? [String: Any])?["level"] as? String { s.effort = effort }
        }
        defer { if known == nil && s.thread != nil { onThread?() } }

        if event == "PermissionRequest" {
            // T3 Code takes the plan and ends the turn by itself: there is nothing to answer.
            if s.thread != nil && raw["tool_name"] as? String == "ExitPlanMode" { close(fd); return store(s) }
            s.status = .waiting
            store(s)
            return ask(raw, for: s, agent: agent, provider: provider, fd: fd)
        }
        if let agent {
            helperEvent(event, of: agent, call: call, in: &s, raw: raw, provider: provider, now: now)
            return store(s)
        }

        let id = raw["tool_use_id"] as? String
        switch event {
        case "SessionStart":
            // After a compaction the turn goes on. What a thread does, T3 Code knows better.
            if raw["source"] as? String != "compact" && s.thread == nil { s.status = .idle }
        case "UserPromptSubmit":
            resolve(sessionKey: key, agent: nil)
            if let ended = Self.endedTasks(in: raw["prompt"] as? String) {
                // Not a person: a background task ended and woke the agent. The turn goes on.
                for task in ended {
                    s.background.removeAll { $0.id == task.id }
                    for i in s.helpers.indices where s.helpers[i].agent == task.id || s.helpers[i].id == task.id {
                        s.helpers[i].end(task.state, at: now)
                    }
                }
                (s.status, s.holding, s.took) = (.working, false, nil)
                s.turnStarted = s.turnStarted ?? now
            } else {
                // Nobody types past an open question in a terminal: what the subagents asked is settled too.
                if s.thread == nil { resolve(sessionKey: key) }
                s.begin(Self.task(from: raw["prompt"] as? String), at: now)
                lookUpBranch(for: key, cwd: s.cwd)
            }
        case "PreToolUse":
            let tool = raw["tool_name"] as? String ?? "", input = raw["tool_input"] as? [String: Any] ?? [:]
            (s.status, s.holding, s.tool, s.action) = (.working, false, tool, Self.describe(tool: tool, input: input))
            s.toolCount += 1
            s.hookStep = Step(id: id ?? UUID().uuidString, tool: tool, input: input, started: now)
            s.step = s.hookStep
            if tool == "TodoWrite" || tool == "update_plan", let list = (input["todos"] ?? input["plan"]) as? [[String: Any]] {
                s.plan = Plan(list) ?? s.plan
            }
            if Self.fileTools.contains(tool), let path = (input["file_path"] ?? input["notebook_path"] ?? input["path"]) as? String {
                s.edit((path as NSString).lastPathComponent)
            }
            let checks = Self.checks(tool: tool, input: input)
            if !checks.isEmpty { s.pendingChecks[id ?? "last"] = checks.joined(separator: ",") }
            remember(id, tool, input)
            if s.thread == nil, tool == "Agent" || tool == "Task", let id {
                let kind = input["subagent_type"] as? String
                s.helpers.append(Helper(id: id, title: Self.subject(tool: tool, input: input) ?? kind ?? L("сабагент"), kind: kind,
                                        provider: provider, model: (input["model"] as? String).map(Self.modelName), started: now))
            }
        case "PostToolUse", "PostToolUseFailure":
            resolve(sessionKey: key, agent: nil)
            let ok = event == "PostToolUse"
            for outcome in outcomes(of: raw, ok: ok) { record(outcome, session: key, project: s.project) }
            if ((raw["tool_input"] as? [String: Any])?["command"] as? String)?.contains("git ") == true { lookUpBranch(for: key, cwd: s.cwd) }
            s.status = .working
            s.endStep(id, at: now)
            for check in (s.pendingChecks.removeValue(forKey: id ?? "last") ?? "").split(separator: ",") {
                switch check {
                case "test": s.testsPassed = ok
                case "commit": if ok { s.committed = true }
                case "push": if ok { s.pushed = true }
                default: break
                }
            }
            if s.thread == nil, let i = s.helpers.firstIndex(where: { $0.id == id }) {
                let result = raw["tool_response"] as? [String: Any] ?? [:]
                s.helpers[i].agent = result["agentId"] as? String ?? s.helpers[i].agent
                s.helpers[i].model = (result["resolvedModel"] as? String).map(Self.modelName) ?? s.helpers[i].model
                s.helpers[i].steps = result["totalToolUseCount"] as? Int ?? s.helpers[i].steps
                // Started in the background it only begins here.
                if result["status"] as? String != "async_launched" { s.helpers[i].end(ok ? .done : .failed, at: now) }
            }
        case "Notification":
            // "idle_prompt" ("Claude is waiting for your input") means the turn is over, not that it needs you.
            let text = raw["message"] as? String ?? ""
            let idle = raw["notification_type"] as? String == "idle_prompt" || Self.isIdleNote(text)
            guard !permissions.contains(where: { $0.sessionKey == key }) else { break }
            if s.status == .working {
                // Esc ends a turn without a Stop event; this note is the first sign of it.
                if idle && silent > 30 && !s.holding && !s.helpers.contains(where: \.isLive) && !(s.thread != nil && t3Live) {
                    (s.status, s.turnStarted, s.action) = (.idle, nil, nil)
                }
            } else if idle {
                (s.status, s.note) = (.done, nil)
            } else {
                (s.status, s.note) = (.attention, Self.firstLine(text, limit: 120))
            }
        case "Stop":
            resolve(sessionKey: key, agent: nil)
            let told = s.status == .done
            let tasks = (raw["background_tasks"] as? [[String: Any]] ?? []).filter {
                !["completed", "failed", "killed"].contains($0["status"] as? String ?? "")
            }
            if s.thread == nil { settle(tasks, in: &s, now: now) }
            (s.tool, s.action) = (nil, nil)
            s.endStep(nil, at: now)
            let words = raw["last_assistant_message"] as? String ?? ""
            if tasks.contains(where: { Self.agentTasks.contains($0["type"] as? String ?? "") }) {
                // The agents it started still work; their results wake it.
                (s.status, s.holding, s.said) = (.working, true, String(Self.plain(words).prefix(400)))
                s.answered(words)
                break
            }
            if !told { s.took = s.turnStarted.map { now.timeIntervalSince($0) } }
            (s.status, s.holding, s.turnStarted) = (.done, false, nil)
            s.answered(words)
            // Short turns (a quick answer you are watching anyway) do not need an island.
            if !told && (s.took ?? 60) >= Settings.agentDoneMinSeconds { announce(s, .done) }
        default:
            break
        }
        store(s)
    }

    /// An agent's process ended. A thread of T3 Code stays: T3 Code ends the process of a quiet thread, and starts another
    /// one when you give the thread to another agent.
    private func end(_ key: String, agent: String?, pid: Int32) {
        if let agent { return resolve(sessionKey: key, agent: agent) }
        guard let i = sessions.firstIndex(where: { $0.id == key }) else { return resolve(sessionKey: key) }
        guard sessions[i].thread != nil && t3Live else {
            resolve(sessionKey: key)
            sessions.remove(at: i)
            changes.removeAll { $0.session == key }
            return
        }
        guard pid <= 1 || sessions[i].pid <= 1 || sessions[i].pid == pid else { return }   // the thread has a new agent already
        resolve(sessionKey: key)
        if sessions[i].pid != 0 { sessions[i].pid = 0 }
    }

    private func store(_ session: Session) {
        var s = session
        // The agent may go on while one of its subagents waits for an answer.
        if s.status == .working && permissions.contains(where: { $0.sessionKey == s.id }) { s.status = .waiting }
        if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.insert(s, at: 0) }
    }

    /// An event from inside a subagent, or from the agent of a delegated task: it tells what that helper does and leaves
    /// the main agent's own step alone.
    private func helperEvent(_ event: String, of agent: String, call: String?, in s: inout Session, raw: [String: Any],
                             provider: Provider, now: Date) {
        if let kind = raw["agent_type"] as? String, !kind.isEmpty { kinds[agent] = kind }
        let id = raw["tool_use_id"] as? String
        switch event {
        case "PreToolUse":
            let tool = raw["tool_name"] as? String ?? "", input = raw["tool_input"] as? [String: Any] ?? [:]
            remember(id, tool, input)
            let step = Step(id: id ?? UUID().uuidString, tool: tool, input: input, started: now)
            helperSteps[agent] = step
            guard s.thread == nil else { return }   // T3 Code lists the helpers of its threads
            let kind = kinds[agent]
            var i = s.helpers.firstIndex { $0.agent == agent } ?? s.helpers.firstIndex { $0.id == call }
                ?? s.helpers.firstIndex { $0.agent == nil && $0.isLive && $0.kind == kind }
            if i == nil {
                s.helpers.append(Helper(id: agent, title: kind ?? L("сабагент"), kind: kind, provider: provider, started: now))
                i = s.helpers.count - 1
            }
            if let i {
                (s.helpers[i].agent, s.helpers[i].state, s.helpers[i].ended, s.helpers[i].step) = (agent, .working, nil, step)
                s.helpers[i].steps += 1
            }
            if s.status == .done || s.status == .idle { (s.status, s.holding) = (.working, true) }
        case "PostToolUse", "PostToolUseFailure":
            resolve(sessionKey: s.id, agent: agent)
            for outcome in outcomes(of: raw, ok: event == "PostToolUse") {
                record(outcome, session: s.id, project: s.project)
                s.add(outcome)
            }
            if helperSteps[agent]?.id == id { helperSteps[agent]?.ended = now }
            if let i = s.helpers.firstIndex(where: { $0.agent == agent && $0.step?.id == id }) { s.helpers[i].step?.ended = now }
            if s.status == .waiting && !permissions.contains(where: { $0.sessionKey == s.id }) { s.status = .working }
        case "UserPromptSubmit", "Stop":
            resolve(sessionKey: s.id, agent: agent)
        default:
            break
        }
    }

    /// What still runs when the agent stops: Claude Code lists its background commands and subagents.
    private func settle(_ tasks: [[String: Any]], in s: inout Session, now: Date) {
        s.background = tasks.compactMap { Background(hook: $0) }
        var live = Set<String>()
        for task in tasks where Self.agentTasks.contains(task["type"] as? String ?? "") {
            guard let id = task["id"] as? String else { continue }
            live.insert(id)
            guard !s.helpers.contains(where: { $0.agent == id || $0.id == id }) else { continue }
            let kind = task["agent_type"] as? String
            let title = Self.firstLine(task["description"] as? String, limit: 90) ?? task["name"] as? String ?? kind ?? L("сабагент")
            s.helpers.append(Helper(id: id, title: title, kind: kind, provider: s.provider, started: now))
        }
        for i in s.helpers.indices where s.helpers[i].isLive && !live.contains(s.helpers[i].agent ?? s.helpers[i].id) {
            s.helpers[i].end(.done, at: now)
        }
    }

    private func ask(_ raw: [String: Any], for s: Session, agent: String?, provider: Provider, fd: Int32) {
        let tool = raw["tool_name"] as? String ?? L("Инструмент")
        let request = Permission(sessionKey: s.id, provider: provider, agent: agent, tool: tool,
                                 summary: Self.revealed(Self.summary(tool: tool, input: raw["tool_input"])), project: s.project,
                                 suggestions: raw["permission_suggestions"], input: raw["tool_input"] as? [String: Any] ?? [:], fd: fd)
        permissions.append(request)
        asked[s.id] = Date()
        // T3 Code was read before the hook came: the card takes the place of the drop.
        if questions.remove(s.id) != nil { onAnswered?(s.id) }
        onPermission?()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.permissionTimeout) { [weak self] in
            self?.answer(request.id, with: nil)
        }
    }

    private func remember(_ id: String?, _ tool: String, _ input: [String: Any]) {
        guard let id, Self.fileTools.contains(tool) || Self.shellTools.contains(tool) else { return }
        if pendingInputs.count > 64 { pendingInputs.removeAll() }
        pendingInputs[id] = (tool, input)
    }

    private func outcomes(of raw: [String: Any], ok: Bool) -> [Outcome] {
        let pending = (raw["tool_use_id"] as? String).flatMap { pendingInputs.removeValue(forKey: $0) }
        return Self.outcomes(tool: raw["tool_name"] as? String ?? pending?.tool ?? "",
                             input: raw["tool_input"] as? [String: Any] ?? pending?.input ?? [:],
                             response: raw["tool_response"] ?? raw["error"], ok: ok, interrupted: raw["is_interrupt"] as? Bool ?? false)
    }

    /// A drop about a turn that ended, broke off or waits for the user.
    private func announce(_ s: Session, _ state: AgentTurn.State, message: String? = nil) {
        // What the turn has changed and checked matters at its end, not beside a question or an error.
        let turn = AgentTurn(state: state, provider: s.provider.rawValue, session: s.id, title: s.title, project: s.project,
                             message: message ?? s.lastMessage ?? "", duration: s.took, pid: s.pid, terminal: s.terminal ?? [:],
                             summary: state == .done ? Self.facts(s) : [])
        // A question stays as long as a request does.
        onDone?(Island(kind: .agentDone(turn), seconds: state == .waiting ? 30 : 8))
        if Settings.agentDoneSound { NSSound(named: state == .failed ? "Basso" : "Glass")?.play() }
    }

    /// Edits of one file add up in its row, which moves to the top; the newest test run replaces the one before; a
    /// push marks the session's last commit.
    private func record(_ outcome: Outcome, session: String, project: String) {
        switch outcome {
        case .file(let path, let added, let removed, let created, let deleted):
            if let i = changes.firstIndex(where: { if case .file(path, _, _, _, _) = $0.outcome { return $0.session == session } else { return false } }),
               case .file(_, let a, let r, let c, _) = changes[i].outcome {
                var row = changes.remove(at: i)
                row.outcome = .file(path: path, added: a + added, removed: r + removed, created: c || created, deleted: deleted)
                changes.insert(row, at: 0)
                return
            }
        case .tests:
            changes.removeAll { if case .tests = $0.outcome { return $0.session == session } else { return false } }
        case .push(let branch):
            if let i = changes.firstIndex(where: { $0.session == session && { if case .commit = $0 { true } else { false } }($0.outcome) }),
               changes[i].pushed == nil {
                changes[i].pushed = branch ?? sessions.first { $0.id == session }?.branch ?? ""
                return
            }
        default:
            break
        }
        changes.insert(Change(session: session, project: project, outcome: outcome), at: 0)
        // Each session keeps its own: one busy agent must not push out what the others did.
        let own = changes.indices.filter { changes[$0].session == session }
        if own.count > 40, let last = own.last { changes.remove(at: last) }
        if changes.count > 200 { changes.removeLast(changes.count - 200) }
    }

    /// Answers a pending request. `nil` closes it without a decision, so the terminal asks as usual.
    /// `updatedInput` carries answers to AskUserQuestion; `mode` switches the permission mode on approval
    /// (e.g. "acceptEdits" after a plan); `message` explains a denial to the agent.
    func answer(_ id: UUID, with decision: Decision?, updatedInput: [String: Any]? = nil,
                mode: String? = nil, message: String? = nil) {
        guard let index = permissions.firstIndex(where: { $0.id == id }) else { return }
        let request = permissions.remove(at: index)
        if let decision {
            asked[request.sessionKey] = Date()
            var body: [String: Any] = ["behavior": decision == .deny ? "deny" : "allow"]
            if decision == .deny { body["message"] = message ?? L("Отклонено в Nook") }
            if decision == .always, let suggestions = request.suggestions { body["updatedPermissions"] = suggestions }
            if decision != .deny, let mode { body["updatedPermissions"] = [["type": "setMode", "mode": mode, "destination": "session"]] }
            if decision != .deny, let updatedInput { body["updatedInput"] = updatedInput }
            let output: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": body]]
            if var data = try? JSONSerialization.data(withJSONObject: output) {
                data.append(UInt8(ascii: "\n"))
                _ = data.withUnsafeBytes { send(request.fd, $0.baseAddress, data.count, 0) }
            }
            if let i = sessions.firstIndex(where: { $0.id == request.sessionKey }) {
                let more = permissions.contains { $0.sessionKey == request.sessionKey }
                // A subagent that was refused does not stop the main agent.
                sessions[i].status = more ? .waiting : decision == .deny && request.agent == nil ? .idle : .working
            }
        }
        close(request.fd)
    }

    enum Decision { case allow, always, deny }

    private func resolve(sessionKey: String) {
        permissions.filter { $0.sessionKey == sessionKey }.forEach { answer($0.id, with: nil) }
    }

    /// Only the cards of one agent: a subagent's question stays open while the main agent goes on.
    private func resolve(sessionKey: String, agent: String?) {
        permissions.filter { $0.sessionKey == sessionKey && $0.agent == agent }.forEach { answer($0.id, with: nil) }
    }

    /// Drops sessions whose agent exited, finished ones after a while (the next prompt brings them back),
    /// and anything silent for six hours. Assigns only on a real change: no redraw or disk write every 5 s.
    private func prune() {
        let now = Date()
        let shown = Set(sessions.map(\.id))
        heardThreads = heardThreads.filter { thread, at in
            now.timeIntervalSince(at) < 6 * 3600 || shown.contains(Session.key(thread: t3.parents[thread] ?? thread))
        }
        asked = asked.filter { now.timeIntervalSince($0.value) < 600 }
        if kinds.count > 200 { kinds = [:] }
        if helperSteps.count > 200 { helperSteps = [:] }
        var kept = sessions.filter { session in
            if session.thread != nil && t3Live { return true }   // `apply` decides
            if session.pid > 1, kill(session.pid, 0) != 0, errno == ESRCH { return false }
            let quiet = now.timeIntervalSince(session.updated)
            if session.status == .done || session.status == .idle { return quiet <= Settings.finishedSessionTTL }
            return quiet <= 6 * 3600
        }
        for i in kept.indices where kept[i].thread == nil && kept[i].holding && kept[i].status == .working
            && now.timeIntervalSince(kept[i].updated) > 900 { kept[i].stopWaiting(at: now) }
        if kept != sessions { sessions = kept }
    }

    // MARK: Threads of T3 Code

    /// Joins T3 Code's threads with what the hooks say. `read` is when the reading began: a hook event after it is newer.
    func apply(_ snapshot: T3Code.Snapshot, _ found: [T3Code.Found], read: Date, live: Bool) {
        let first = live && !t3Live, last = t3
        (t3, t3Live) = (snapshot, live)
        let old = sessions
        var list = old
        if live { moveToThreads(&list) }
        for t in snapshot.threads.sorted(by: { ($0.started ?? .distantPast) < ($1.started ?? .distantPast) }) {
            let key = Session.key(thread: t.id)
            // Answered in T3 Code, or never asked there (it settles some calls by itself): Nook's card closes.
            if t.phase != .waiting {
                for card in permissions where card.sessionKey == key
                    && (card.created < t.answered ?? .distantPast || read.timeIntervalSince(card.created) > 4) { answer(card.id, with: nil) }
            }
            let i = list.firstIndex { $0.id == key }
            switch (i, joined(t, i.map { list[$0] }, read: read)) {
            case (let i?, let s?): list[i] = s
            case (let i?, nil): list.remove(at: i)
            case (nil, let s?): list.insert(s, at: 0)
            case (nil, nil): break
            }
        }
        let shown = Set(snapshot.threads.map(\.id))
        list.removeAll { s in
            guard let thread = s.thread, !shown.contains(thread) else { return false }
            // Closed T3 Code: its agents may still run for a moment, then `prune` sees their processes end.
            return live ? read.timeIntervalSince(s.heard ?? .distantPast) > 5 : s.heard == nil || s.pid <= 1
        }
        for item in found {
            let key = Session.key(thread: item.thread)
            guard let i = list.firstIndex(where: { $0.id == key }) else { continue }
            record(item.outcome, session: key, project: list[i].project)
            // The drop tells of this turn; the result may still be from the one before.
            if item.at >= list[i].turn ?? .distantPast { list[i].add(item.outcome) }
            if case .commit = item.outcome { lookUpBranch(for: key, cwd: list[i].cwd) }
        }
        if list != sessions { sessions = list }
        // A thread that went away takes its results along.
        let keys = Set(list.map(\.id))
        if changes.contains(where: { $0.session.hasPrefix("t3:") && !keys.contains($0.session) }) {
            changes.removeAll { $0.session.hasPrefix("t3:") && !keys.contains($0.session) }
        }
        if !first { news(since: old, last) }
        t3Read = read
    }

    /// T3 Code was switched off in the settings: its threads go, their questions stay with T3 Code.
    func forgetThreads() {
        for s in sessions where s.thread != nil { resolve(sessionKey: s.id) }
        if sessions.contains(where: { $0.thread != nil }) { sessions.removeAll { $0.thread != nil } }
        (t3, t3Live, heardThreads) = (T3Code.Snapshot(), false, [:])
    }

    /// The first events of an agent may come before T3 Code has written which thread, or whose delegated task, it works for.
    private func moveToThreads(_ list: inout [Session]) {
        for session in list {
            guard let thread = session.thread ?? t3.natives[session.id] else { continue }
            let root = t3.parents[thread], key = Session.key(thread: root ?? thread)
            guard key != session.id else { continue }
            for i in permissions.indices where permissions[i].sessionKey == session.id {
                permissions[i].sessionKey = key
                if root != nil { permissions[i].agent = permissions[i].agent ?? thread }
            }
            for i in changes.indices where changes[i].session == session.id { changes[i].session = key }
            guard let i = list.firstIndex(where: { $0.id == session.id }) else { continue }
            if root != nil || list.contains(where: { $0.id == key }) { list.remove(at: i) } else { list[i].id = key }
        }
    }

    /// One thread: T3 Code knows the title, the subagents and the end of a turn, the hooks know the last seconds.
    /// nil: nothing to show (finished long ago, or put away in T3 Code).
    private func joined(_ t: T3Thread, _ old: Session?, read: Date) -> Session? {
        let key = Session.key(thread: t.id), asking = permissions.contains { $0.sessionKey == key }
        let heard = old?.heard, current = read.timeIntervalSince(heard ?? .distantPast) >= 2
        let ago = read.timeIntervalSince(t.ended ?? .distantPast)
        if t.isOver(at: read, ttl: Settings.finishedSessionTTL) && current && !asking { return nil }

        var s = old ?? Session(id: key, provider: t.provider, cwd: t.folder, status: .idle, updated: t.active, pid: 0)
        (s.provider, s.title, s.projectName) = (t.provider, t.title.isEmpty ? nil : t.title, t.project.isEmpty ? nil : t.project)
        (s.model, s.effort, s.context) = (t.model ?? s.model, t.effort ?? s.effort, t.context)
        (s.background, s.said, s.updated) = (t.background, t.said, max(s.updated, t.active))
        s.plan = t.plan ?? (s.turn == t.started ? s.plan : nil)
        // T3 Code keeps the branch the thread began on; the folder knows the one it is on now.
        s.branch = s.branch ?? t.branch
        if heard == nil { s.cwd = t.folder }
        if s.terminal == nil { s.terminal = ["__CFBundleIdentifier": T3Code.bundleID, "T3CODE_THREAD_ID": t.id] }
        s.helpers = t.helpers.map { helper in
            guard let agent = helper.agent else { return helper }
            var helper = helper
            helper.kind = kinds[agent]
            if helper.isLive { helper.step = Step.now(hook: helperSteps[agent], read: helper.step, since: helper.started, reading: read) }
            return helper
        }
        s.step = t.step == nil && current ? nil : Step.now(hook: s.hookStep, read: t.step, since: t.started ?? .distantPast, reading: read)

        if s.status == .waiting && !asking && t.phase == .working && isAnswered(t) { s.status = .working }
        guard current || old == nil else { return s }
        if s.turn != t.started {
            s.turn = t.started
            if (heard ?? .distantPast) < (t.started ?? .distantPast) || heard == nil {   // no hook has begun this turn
                s.forgetFacts()
                lookUpBranch(for: key, cwd: t.folder)
            }
        }
        (s.prompt, s.toolCount, s.holding, s.failure, s.choices) = (t.prompt, t.steps, t.holding, t.failure, t.choices)
        if asking {
            s.status = .waiting
            return s
        }
        switch t.phase {
        case .waiting:
            (s.status, s.note, s.turnStarted) = (.attention, t.question, t.started)
        case .working:
            // The hook has reported the end of this turn; T3 Code still closes it.
            if let heard, s.status == .done, !t.holding, t.started ?? .distantPast < heard, t.active < heard.addingTimeInterval(3) { break }
            (s.status, s.note, s.turnStarted, s.took) = (.working, nil, t.started, nil)
        case .done, .failed, .stopped:
            // The agent's own word about the end is on its way, if it has hooks in this turn.
            if let heard, s.status == .working, ago < 3, heard >= t.started ?? .distantPast { break }
            s.status = t.phase == .stopped ? .idle : .done
            if let started = t.started, let ended = t.ended { s.took = ended.timeIntervalSince(started) }
            (s.tool, s.action, s.note, s.turnStarted) = (nil, nil, nil, nil)
            if s.step?.ended == nil { s.step?.ended = t.ended }
            if let words = t.words, s.reply != words { s.answered(words) }
        }
        return s
    }

    /// T3 Code has taken an answer since Nook last showed, or answered, a card of this thread.
    private func isAnswered(_ t: T3Thread) -> Bool {
        (asked[Session.key(thread: t.id)] ?? .distantPast) < (t.answered ?? .distantPast)
    }

    /// Drops for what only T3 Code knows: a question without a card, the end of a turn whose agent has no hooks.
    private func news(since old: [Session], _ last: T3Code.Snapshot) {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for s in sessions where s.thread != nil {
            let was = before[s.id], t = t3.threads.first { $0.id == s.thread }
            // A turn may begin and end between two readings (its rows come a moment late); one with hooks has told of its end itself.
            let isMissed = was?.turn != s.turn && (s.heard ?? .distantPast) < (s.turn ?? .distantPast)
                && (t?.ended ?? .distantPast) > t3Read.addingTimeInterval(-5)
            switch s.status {
            case .attention:
                if was?.status == .attention {
                    // The same question, unless T3 Code has taken an answer in between.
                    guard t?.answered != last.threads.first(where: { $0.id == s.thread })?.answered else { break }
                    if questions.remove(s.id) != nil { onAnswered?(s.id) }
                } else {
                    // Not the one just answered in Nook: T3 Code has yet to hear of it.
                    guard was?.status != .waiting, t.map(isAnswered) ?? false || Date().timeIntervalSince(asked[s.id] ?? .distantPast) > 180
                    else { break }
                }
                questions.insert(s.id)
                announce(s, .waiting, message: s.note)
            case .done where was?.isLive == true || isMissed:
                if let failure = s.failure { announce(s, .failed, message: failure) }
                else if (s.took ?? 0) >= Settings.agentDoneMinSeconds { announce(s, .done) }
            default:
                break
            }
        }
        for id in questions where sessions.first(where: { $0.id == id })?.status != .attention {
            questions.remove(id)
            onAnswered?(id)
        }
    }

    // MARK: Processes

    private static func processName(_ pid: Int32) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }.lowercased()
    }

    /// The PID still belongs to an agent (and was not reused by another program).
    private static func isAgent(_ pid: Int32) -> Bool {
        guard let name = processName(pid) else { return false }
        return name.contains("claude") || name.contains("codex") || name == "node"
    }

    /// A process an agent started, directly or not: `--answer` and `--dictate` from it are refused. An agent process
    /// (claude, codex, node) above the caller means yes. So does a chain that reaches launchd without passing an app
    /// (Terminal, Raycast) or a part of macOS (Shortcuts runs scripts from a system service): an agent's `( … & )` or
    /// nohup leaves a process that launchd adopts, with no agent above it any more.
    private static func runsUnderAgent(_ start: pid_t) -> Bool {
        var pid = start
        var vouched = false
        for _ in 0..<64 where pid > 1 {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return true }
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                .lowercased()
            if name.contains("claude") || name.contains("codex") || name == "node" { return true }
            // Not the caller itself: `Nook --answer` is a binary inside an app bundle.
            if pid != start && !vouched { vouched = isAppOrSystem(pid) }
            pid = info.kp_eproc.e_ppid
        }
        return !vouched
    }

    private static func isAppOrSystem(_ pid: pid_t) -> Bool {
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited { return true }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))   // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path).hasPrefix("/System/")
    }

    /// Walks up from the hook's parent to the claude / codex process, so liveness checks survive
    /// an intermediate shell. Returns 0 when no agent process is found (then only age prunes the session).
    private static func agentProcess(from start: Int32) -> Int32 {
        var pid = start
        for _ in 0..<6 where pid > 1 {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                .lowercased()
            if name.contains("claude") || name.contains("codex") || name == "node" { return pid }
            pid = info.kp_eproc.e_ppid
        }
        return 0
    }

    // MARK: Session details

    /// One readable line from a markdown reply: no **, `, # or list dashes, single spaces.
    static func plain(_ markdown: String) -> String {
        var text = markdown
        for mark in ["**", "__", "`"] { text = text.replacingOccurrences(of: mark, with: "") }
        let lines = text.split(whereSeparator: \.isNewline).map { line -> String in
            var l = line.trimmingCharacters(in: .whitespaces)
            while l.hasPrefix("#") { l.removeFirst() }
            if l.hasPrefix("- ") || l.hasPrefix("* ") { l.removeFirst(2) }
            return l.trimmingCharacters(in: .whitespaces)
        }
        return lines.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// One thing a turn did, for the done island and the session card.
    struct TurnFact: Equatable, Hashable {
        let text: String
        let symbol: String
        /// nil: neutral; true: good (tests passed); false: bad (tests failed).
        let good: Bool?
    }

    static func facts(_ s: Session) -> [TurnFact] {
        var facts: [TurnFact] = []
        if !s.edited.isEmpty {
            facts.append(TurnFact(text: Format.count(s.edited.count, "файл", "файла", "файлов"), symbol: "pencil", good: nil))
        }
        if let passed = s.testsPassed {
            // The mark and the colour carry the result; the word stays short for the island.
            facts.append(TurnFact(text: L("тесты"), symbol: passed ? "checkmark" : "xmark", good: passed))
        }
        if s.committed { facts.append(TurnFact(text: L("коммит"), symbol: "smallcircle.filled.circle", good: nil)) }
        if s.pushed { facts.append(TurnFact(text: "push", symbol: "arrow.up", good: nil)) }
        return facts
    }

    /// What a shell command does that is worth reporting: a test run, `git commit`, `git push` (one command can do several).
    static func checks(tool: String, input: [String: Any]) -> [String] {
        guard ["Bash", "shell", "exec_command", "local_shell"].contains(tool) else { return [] }
        let command = bare((input["command"] as? String) ?? (input["command"] as? [String])?.joined(separator: " ") ?? (input["cmd"] as? String) ?? "")
        let range = NSRange(command.startIndex..., in: command)
        return checkRules.compactMap { check, rules in rules.contains { $0.firstMatch(in: command, range: range) != nil } ? check : nil }
    }

    /// Compiled once: every command of every agent goes through them, hundreds at a time when Nook starts.
    private static let checkRules: [(String, [NSRegularExpression])] = {
        let git = #"\bgit\s+(?:-[Cc]\s+\S+\s+)*"#
        let options = #"(?:\s+(?:-(?:-filter|-prefix|-dir|-cwd|-workspace|-project|F|C|w)(?:=|\s+)\S+|-\S+))*"#
        // A runner counts where a command stands: "pip install pytest" and "cat jest.config.js" test nothing.
        let start = #"(?:^|[\n;&|({"'])\s*(?:\w+=\S*\s+)*(?:(?:do|then|else|sudo|time|env|npx|bunx|node|timeout\s+\S+|(?:npm|pnpm|yarn|bun|uv|poetry|pipenv|pdm|hatch|bundle)"#
            + options + #"(?:\s+(?:run|exec|dlx|x))?)"# + options + #"\s+(?:\w+=\S*\s+)*)*"#
        let runner = #"(?:[^\s"';&|]*/)?(?:pytest|jest|vitest|mocha|rspec|phpunit|ctest|tox)(?:\.[cm]?js)?(?![\w./=-])"#
        let tests = [#"\b(?:npm|pnpm|yarn|bun)"# + options + #"(?:\s+(?:run|workspace\s+\S+))?"# + options + #"\s+test\b"#,
                     #"\b(?:swift|cargo|go|dotnet|deno|mix|flutter)\s+test\b"#, start + runner, #"\bmake\s+(?:test|check)\b"#,
                     #"\bxcodebuild\b.*\btest\b"#, #"\bgradlew?\s+test\b"#, #"\bpython3?\s+-m\s+(?:pytest|unittest)\b"#]
        return [("commit", [git + #"commit\b"#]), ("push", [git + #"push\b"#]), ("test", tests)]
            .map { ($0, $1.map { try! NSRegularExpression(pattern: $0) }) }
    }()

    /// The command without the texts in it: what stands in quotes, comments and heredocs does not run ("git commit -m 'Fix
    /// npm test'" tests nothing), unless a shell gets it with `-c`.
    static func bare(_ command: String) -> String {
        let heredoc = #"(?s)(?<!<)(<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\2[^\n]*)\n(?:(?:.*?\n)??[ \t]*\3(?!\w)|.*\z)"#
        let quoted = #""(?:[^"\\]|\\.)*"|'[^']*'"#
        return String(command.prefix(20_000))
            .replacingOccurrences(of: heredoc, with: "$1\n", options: .regularExpression)
            .replacingOccurrences(of: #"(\\.|-l?c\s+(?:"# + quoted + "))|" + quoted + #"|(?<!\S)#[^\n]*"#, with: "$1\"\"", options: .regularExpression)
    }

    static func isIdleNote(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains("waiting for your input")
    }

    /// "Edit · Views.swift", "Bash · npm test", "grifs · search_sections".
    static func describe(tool: String, input: [String: Any]) -> String {
        guard let about = subject(tool: tool, input: input), !about.isEmpty else { return tool }
        if tool.hasPrefix("mcp__") { return about }
        return "\(tool) · \(about.count > 70 ? String(about.prefix(70)) + "…" : about)"
    }

    // MARK: Long shell commands

    static let shellScriptURL = supportDir.appendingPathComponent("nook.zsh")

    /// The notch can be seen by others (screen sharing, people nearby): values after "=" or ":" of
    /// secret-looking names, Authorization headers and long token-like words are shown as •••.
    static func masked(_ command: String) -> String {
        var text = command
        let rules = [
            #"(?i)(authorization:\s*(?:bearer|basic|token)?\s*)("[^"]*"|'[^']*'|[^\s"']+)"#,
            #"(?i)(--?(?:password|passwd|pass|token|secret|api-?key|key|auth)\s+)("[^"]*"|'[^']*'|\S+)"#,
            #"(?i)((?:token|secret|password|passwd|pwd|api[_-]?key|key|bearer|credential)[A-Za-z0-9_-]*\s*[=:]\s*)("[^"]*"|'[^']*'|\S+)"#,
            #"(?i)(://[^:/\s]+:)([^@\s]+)(?=@)"#,
        ]
        for rule in rules {
            text = text.replacingOccurrences(of: rule, with: "$1•••", options: .regularExpression)
        }
        return text.replacingOccurrences(of: #"\b[A-Za-z0-9_\-+/]{32,}={0,2}"#, with: "•••", options: .regularExpression)
    }

    /// A finished long command from the zsh integration: island unless you are looking at that terminal.
    private func commandDone(_ raw: [String: Any]) {
        func decoded(_ key: String) -> String {
            (raw[key] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let command = decoded("cmd64").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        let seconds = (raw["seconds"] as? NSNumber)?.doubleValue ?? 0
        let exit = (raw["exit"] as? NSNumber)?.intValue ?? 0
        let shell = (raw["shell"] as? NSNumber)?.int32Value ?? 0
        io.async { [weak self] in
            let env = shell > 1 ? Self.environment(of: shell).filter { Self.terminalKeys.contains($0.key) && !$0.value.isEmpty } : [:]
            let paneFocused = Self.herdrPaneFocused(env)
            DispatchQueue.main.async {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let terminalInFront = front != nil && front == env["__CFBundleIdentifier"]
                // In front and (no herdr, or its pane is the one on screen): you saw it finish.
                if terminalInFront && (paneFocused ?? true) { return }
                self?.onDone?(Island(kind: .command(text: String(Self.masked(command).prefix(160)), seconds: seconds, exit: exit,
                                                    pid: shell, terminal: env), seconds: 7))
                if Settings.agentDoneSound { NSSound(named: exit == 0 ? "Glass" : "Basso")?.play() }
            }
        }
    }

    /// nil when the command did not run inside herdr.
    private static func herdrPaneFocused(_ env: [String: String]) -> Bool? {
        guard let pane = env["HERDR_PANE_ID"], let bin = herdrBinary else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.environment = childEnvironment
        process.arguments = ["pane", "get", pane]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil, finish(process, within: 2) else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let paneInfo = (root?["result"] as? [String: Any])?["pane"] as? [String: Any]
        return paneInfo?["focused"] as? Bool
    }

    static func writeShellScript() {
        let script = #"""
        # Nook: an island in the notch when a long command finishes. Sourced from ~/.zshrc; safe to remove.
        [[ -o interactive ]] || return
        zmodload zsh/datetime 2>/dev/null || return
        typeset -g __nook_cmd __nook_start
        __nook_preexec() { __nook_cmd=$1; __nook_start=$EPOCHREALTIME }
        __nook_precmd() {
          local code=$?
          [[ -n $__nook_start ]] || return
          local secs=$(( EPOCHREALTIME - __nook_start )) cmd=$__nook_cmd
          __nook_start=
          (( secs >= ${NOOK_MIN_SECONDS:-20} )) || return
          # Interactive programs are not "waiting for a result".
          local first=${${(z)cmd}[1]:t}
          [[ " vim nvim vi nano emacs less more man top htop btop ssh mosh tmux herdr claude codex watch tail fzf lazygit tig " == *" $first "* ]] && return
          local hook="$HOME/Library/Application Support/Nook/agent-hook.sh"
          [[ -x $hook ]] || return
          local c64=$(print -rn -- "$cmd" | /usr/bin/base64 | tr -d '\n') d64=$(print -rn -- "$PWD" | /usr/bin/base64 | tr -d '\n')
          printf '{"cmd64":"%s","cwd64":"%s","seconds":%d,"exit":%d,"shell":%d}' "$c64" "$d64" "${secs%.*}" "$code" "$$" \
            | "$hook" CommandDone shell &!
        }
        autoload -Uz add-zsh-hook
        add-zsh-hook preexec __nook_preexec
        add-zsh-hook precmd __nook_precmd

        """#
        try? script.write(to: shellScriptURL, atomically: true, encoding: .utf8)
    }

    /// Adds one `source` line to ~/.zshrc (after a backup). Runs only from the menu, on the user's click.
    static func installShellIntegration() -> (ok: Bool, message: String) {
        writeShellScript()
        let rc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
        let existing = (try? String(contentsOf: rc, encoding: .utf8)) ?? ""
        if existing.contains(shellScriptURL.path) { return (true, L("Уже подключено. Новые вкладки терминала сообщают о долгих командах.")) }
        do {
            if !existing.isEmpty {
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let copy = rc.appendingPathExtension("bak-nook-\(stamp)")
                try existing.write(to: copy, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            }
            let path = shellScriptURL.path
            let line = "\n# Nook: island when a long command finishes\n[ -f \"\(path)\" ] && source \"\(path)\"\n"
            if FileManager.default.fileExists(atPath: rc.path) {
                let handle = try FileHandle(forWritingTo: rc)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } else {
                // A fresh account has no ~/.zshrc, and FileHandle cannot open a missing file.
                // `.withoutOverwriting` fails instead of replacing anything that appeared meanwhile.
                try Data(line.utf8).write(to: rc, options: .withoutOverwriting)
            }
            let done = existing.isEmpty ? L("Добавлено в ~/.zshrc.") : L("Добавлено в ~/.zshrc (копия рядом).")
            return (true, L("\(done) Откройте новую вкладку терминала. Порог: 20 с, меняется через NOOK_MIN_SECONDS."))
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: Terminal

    /// Only identifiers are taken from an agent's environment, never a program path to run.
    private static let terminalKeys: Set<String> = ["__CFBundleIdentifier", "TERM_PROGRAM",
                                                    "HERDR_WORKSPACE_ID", "HERDR_TAB_ID", "HERDR_PANE_ID",
                                                    "TMUX", "TMUX_PANE", "T3CODE_THREAD_ID"]

    /// herdr from its usual install locations only.
    static var herdrBinary: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/herdr", "/opt/homebrew/bin/herdr", "/usr/local/bin/herdr"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Children get a minimal environment, so variables like PERL5OPT or DYLD_* never reach them.
    static var childEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
         "LANG": "en_US.UTF-8"]
    }

    /// Reads, once, where the agent runs from its environment (own processes only; no prompt).
    private func lookUpTerminal(for key: String, pid: Int32) {
        io.async { [weak self] in
            let env = Self.environment(of: pid).filter { Self.terminalKeys.contains($0.key) && !$0.value.isEmpty }
            DispatchQueue.main.async {
                guard let self, let i = self.sessions.firstIndex(where: { $0.id == key }) else { return }
                if self.sessions[i].terminal != env { self.sessions[i].terminal = env }
            }
        }
    }

    /// Environment of a process via KERN_PROCARGS2: argc, executable path, arguments, then KEY=VALUE strings.
    static func environment(of pid: Int32) -> [String: String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [:] }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        let strings = buffer[MemoryLayout<Int32>.size..<size].split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        // strings[0] is the executable path, then argc arguments, then the environment.
        var env: [String: String] = [:]
        for entry in strings.dropFirst(1 + Int(argc)) {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return env
    }

    /// Brings back the exact place an agent runs: its herdr tab or tmux pane, then the terminal app.
    /// In the user's own tmux directory (after resolving "..") and owned by the user: a socket elsewhere could
    /// be a fake server.
    private static func ownTmuxSocket(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.hasPrefix("/private/tmp/tmux-\(getuid())/") else { return false }
        var info = stat()
        return lstat(resolved, &info) == 0 && info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFSOCK
    }

    static func focus(pid: Int32, terminal: [String: String]?) {
        let t = terminal ?? [:]
        DispatchQueue.global(qos: .userInitiated).async {
            if let thread = t["T3CODE_THREAD_ID"], let link = T3Code.link(to: thread) {
                return DispatchQueue.main.async { NSWorkspace.shared.open(link) }
            }
            if let workspace = t["HERDR_WORKSPACE_ID"], let tab = t["HERDR_TAB_ID"], let bin = herdrBinary {
                run(bin, ["workspace", "focus", workspace])
                run(bin, ["tab", "focus", tab])
            } else if let pane = t["TMUX_PANE"], let socket = t["TMUX"]?.split(separator: ",").first.map(String.init),
                      // Only the user's own tmux server directory: a socket elsewhere could be a fake server.
                      Self.ownTmuxSocket(socket), let bin = Self.tmuxBinary {
                run(bin, ["-S", socket, "select-window", "-t", pane])
                run(bin, ["-S", socket, "select-pane", "-t", pane])
            }
            DispatchQueue.main.async {
                if let id = t["__CFBundleIdentifier"],
                   let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                    app.activate()
                } else {
                    NotchModel.activateApp(owning: pid)
                }
            }
        }
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = childEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil, finish(process, within: 3) else { return false }
        return process.terminationStatus == 0
    }

    private static var tmuxBinary: String? {
        ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first(where: FileManager.default.isExecutableFile(atPath:))
    }

    // MARK: Reply

    /// Nook can type into the session's terminal (its herdr pane or tmux pane) and the agent waits for a prompt.
    /// Never while a request or a terminal dialog may be open (waiting, attention): typed text and Enter could
    /// pick an option there.
    func canReply(_ session: Session) -> Bool {
        guard session.thread == nil, session.status == .done || session.status == .idle,
              permissions.allSatisfy({ $0.sessionKey != session.id }) else { return false }
        let t = session.terminal ?? [:]
        return (t["HERDR_PANE_ID"] != nil && Self.herdrBinary != nil) || (t["TMUX_PANE"] != nil && t["TMUX"] != nil)
    }

    /// Types `text` into the agent's terminal and presses Enter. One line: a newline would send the text early.
    /// The answer comes on the main thread.
    func reply(to key: String, text: String, done: @escaping (Bool) -> Void) {
        let line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, let session = sessions.first(where: { $0.id == key }), canReply(session) else { done(false); return }
        let t = session.terminal ?? [:]
        let message = String(line.prefix(4000))
        DispatchQueue.global(qos: .userInitiated).async {
            var ok = false
            if let pane = t["HERDR_PANE_ID"], let bin = Self.herdrBinary {
                // herdr takes everything after the pane id literally (also text that starts with "-").
                ok = Self.run(bin, ["pane", "send-text", pane, message])
                // The agent's input reads fast typing as a paste; Enter right after it can land inside the paste.
                usleep(300_000)
                ok = ok && Self.run(bin, ["pane", "send-keys", pane, "enter"])
            } else if let pane = t["TMUX_PANE"], let socket = t["TMUX"]?.split(separator: ",").first.map(String.init),
                      Self.ownTmuxSocket(socket), let bin = Self.tmuxBinary {
                ok = Self.run(bin, ["-S", socket, "send-keys", "-t", pane, "-l", "--", message])
                usleep(300_000)
                ok = ok && Self.run(bin, ["-S", socket, "send-keys", "-t", pane, "Enter"])
            }
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Waits for a child with a deadline; a hung herdr or tmux is stopped instead of blocking a queue forever.
    private static func finish(_ process: Process, within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); return false }
        return true
    }

    /// Branch of the repository the agent works in. Skips folders macOS guards with a permission prompt.
    private func lookUpBranch(for key: String, cwd: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let guarded = ["/Desktop", "/Documents", "/Downloads", "/Library/Mobile Documents"].map { home + $0 }
        branchChecked.insert(cwd)
        guard !cwd.isEmpty, !guarded.contains(where: { cwd.hasPrefix($0) }) else { return }
        io.async { [weak self] in
            let branch = Self.gitBranch(at: cwd)
            DispatchQueue.main.async {
                guard let self, let i = self.sessions.firstIndex(where: { $0.id == key }) else { return }
                if self.sessions[i].branch != branch { self.sessions[i].branch = branch }
            }
        }
    }

    private static func gitBranch(at path: String) -> String? {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: path)
        for _ in 0..<12 {
            let git = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: git.path, isDirectory: &isDir) {
                var gitDir = git
                if !isDir.boolValue {
                    // A worktree: ".git" is a file pointing at the real git dir.
                    guard let text = smallFile(git),
                          let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                    let target = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
                    gitDir = URL(fileURLWithPath: target, relativeTo: dir).standardizedFileURL
                }
                guard let head = smallFile(gitDir.appendingPathComponent("HEAD")) else { return nil }
                let ref = head.trimmingCharacters(in: .whitespacesAndNewlines)
                return ref.hasPrefix("ref: refs/heads/") ? String(ref.dropFirst(16).prefix(100)) : String(ref.prefix(7))
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    /// A project folder is untrusted: ".git" or "HEAD" could be a link to /dev/zero or a pipe that never ends.
    /// Reads only a regular file of at most 4 KB.
    private static func smallFile(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4096)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func summary(tool: String, input: Any?) -> String {
        guard let input = input as? [String: Any] else { return "" }
        if tool == "AskUserQuestion", let first = (input["questions"] as? [[String: Any]])?.first?["question"] as? String {
            return first
        }
        if tool == "ExitPlanMode", let plan = input["plan"] as? String { return firstLine(plan, limit: 200) ?? L("План") }
        // The main field first, then every other field in full: what you approve is exactly what you can read.
        // (A tool could put a harmless "description" first and the real action in another field.)
        var rest = input
        var head = ""
        for key in ["command", "file_path", "path", "url", "pattern", "description", "prompt"] {
            if let value = input[key] as? String, !value.isEmpty { head = value; rest.removeValue(forKey: key); break }
        }
        guard !rest.isEmpty else { return head }
        let details = rest.keys.sorted().map { key -> String in
            let value = rest[key]!
            if let text = value as? String { return "\(key): \(text)" }
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
               let text = String(data: data, encoding: .utf8) { return "\(key): \(text)" }
            return "\(key): \(value)"
        }.joined(separator: "\n")
        return head.isEmpty ? details : "\(head)\n\n\(details)"
    }

    /// What an agent sent, with nothing hidden: invisible and direction-changing characters as codes (⟨U+202E⟩), a
    /// long run of spaces as ⟨␠×N⟩. A harmless start could otherwise push the real command out of the card or
    /// show its parts in another order (Trojan Source).
    static func revealed(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            var run = 1
            while i + run < scalars.count && scalars[i + run] == scalar { run += 1 }
            let category = scalar.properties.generalCategory
            let lineEnd = scalar == "\r" && run == 1 && i + 1 < scalars.count && scalars[i + 1] == "\n"   // Windows text
            let hidden = category == .format || category == .lineSeparator || category == .paragraphSeparator
                || (category == .spaceSeparator && scalar != " ")
                || (category == .control && scalar != "\n" && scalar != "\t" && !lineEnd)
            if hidden {
                let code = String(format: "U+%04X", scalar.value)
                out.append(contentsOf: (run > 1 ? "⟨\(code) ×\(run)⟩" : "⟨\(code)⟩").unicodeScalars)
            } else if scalar == " " && run >= 40 {
                out.append(contentsOf: "⟨␠×\(run)⟩".unicodeScalars)
            } else {
                for _ in 0..<run { out.append(scalar) }
            }
            i += run
        }
        return String(out)
    }

    /// Client side of the command line (`--answer`, `--show`, `--timer`, `--prompt`):
    /// one JSON line to the running app over the owner-only socket, with the token.
    static func sendCommand(_ fields: [String: String]) -> Bool {
        guard let token = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let data = try? JSONSerialization.data(withJSONObject: fields.merging(["token": token]) { $1 })
        else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(buffer.count - 1))) }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return false }
        var line = data
        line.append(UInt8(ascii: "\n"))
        return line.withUnsafeBytes { send(fd, $0.baseAddress, line.count, 0) } == line.count
    }

    // MARK: Hook installation

    private static func loadToken() -> String {
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8), existing.count >= 32 {
            return existing.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try? token.write(to: tokenURL, atomically: true, encoding: .utf8)
        chmod(tokenURL.path, 0o600)
        return token
    }

    static func writeHookScript() {
        let script = """
        #!/bin/sh
        # Nook agent hook: forwards Claude Code / Codex hook events to Nook over a local socket.
        e=$1
        case "$2" in codex) p=codex ;; shell) p=shell ;; *) p=claude ;; esac
        s="\(socketPath)"
        t=$(cat "\(tokenURL.path)" 2>/dev/null)
        d=$(cat)
        [ -S "$s" ] || exit 0
        [ -n "$d" ] || d='{}'
        m=$(printf '{"provider":"%s","event":"%s","pid":%s,"token":"%s","raw":%s}' "$p" "$e" "$PPID" "$t" "$d")
        if [ "$e" = "PermissionRequest" ]; then
          printf '%s\\n' "$m" | /usr/bin/nc -U -w 120 "$s" 2>/dev/null
        else
          printf '%s\\n' "$m" | /usr/bin/nc -U -w 1 "$s" >/dev/null 2>&1
        fi
        # Always succeed: Nook being closed must never show a hook error in the agent.
        exit 0

        """
        try? script.write(to: hookURL, atomically: true, encoding: .utf8)
        chmod(hookURL.path, 0o700)
    }

    static let hookEvents = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                             "PermissionRequest", "Notification", "Stop"]

    /// Claude Code also reports failed tools (failed tests in the turn summary). Codex may not know this event.
    static func events(for provider: String) -> [String] {
        provider == "claude" ? hookEvents + ["PostToolUseFailure"] : hookEvents
    }

    /// Nook's hook is in the file but some event Nook needs now is missing (added in a newer Nook).
    private static func lacksEvents(_ url: URL, provider: String) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let hooks = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["hooks"] as? [String: Any]
        else { return false }
        return events(for: provider).contains { event in
            !(hooks[event] as? [[String: Any]] ?? []).contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains(hookURL.path) == true }
            }
        }
    }

    /// Adds Nook hooks to Claude Code and Codex and removes Notchy's. Other hooks stay untouched.
    static func installHooks() -> (ok: Bool, message: String) {
        writeHookScript()
        let home = FileManager.default.homeDirectoryForCurrentUser
        var notes: [String] = []
        var ok = true
        for agent in agentConfigs {
            let url = home.appendingPathComponent(agent.file)
            guard FileManager.default.fileExists(atPath: home.appendingPathComponent(agent.dir).path) else { continue }
            do {
                try patch(url, provider: agent.provider)
                if agent.provider == "codex" { try enableCodexHooks() }
                notes.append("✓ ~/\(agent.file)")
            } catch {
                ok = false
                notes.append("✗ ~/\(agent.file): \(error.localizedDescription)")
            }
        }
        if notes.isEmpty { return (false, L("Claude Code и Codex не найдены: нет папок ~/.claude и ~/.codex.")) }
        if agentConfigs.contains(where: { $0.provider == "codex" && FileManager.default.fileExists(atPath: home.appendingPathComponent($0.dir).path) }) {
            notes.append(L("Codex может один раз спросить, доверять ли хукам Nook — разреши."))
        }
        notes.append(L("Уже запущенные агенты перезапусти, чтобы они подхватили хуки."))
        return (ok, notes.joined(separator: "\n"))
    }

    /// Two copies per file, owner-only (these configs can hold tokens): `<name>.bak-nook` is the file as it was
    /// before Nook first changed it and is never overwritten; `<name>.bak-nook-prev` is the state before the
    /// latest change.
    private static func backup(_ data: Data, of url: URL) throws {
        let first = url.appendingPathExtension("bak-nook")
        let copy = FileManager.default.fileExists(atPath: first.path) ? url.appendingPathExtension("bak-nook-prev") : first
        try data.write(to: copy, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
    }

    /// Codex runs hooks only with `[features] hooks = true` in ~/.codex/config.toml. Changes just that key
    /// (after a backup); a config that sets features in another form is left alone.

    static func enableCodexHooks() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml").resolvingSymlinksInPath()
        let original = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = original.components(separatedBy: "\n")
        func trimmed(_ i: Int) -> String { lines[i].trimmingCharacters(in: .whitespaces) }
        func key(_ i: Int) -> String { trimmed(i).components(separatedBy: "=").first?.trimmingCharacters(in: .whitespaces) ?? "" }
        func header(_ i: Int) -> String? {
            let line = trimmed(i).components(separatedBy: "#").first!.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), line.hasSuffix("]"), !line.hasPrefix("[[") || line.hasSuffix("]]") else { return nil }
            return line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        }
        // Several [features] tables, or anything unusual: leave the file to the person.
        let featureTables = lines.indices.filter { header($0) == "features" }
        if featureTables.count > 1 { return }
        if let start = featureTables.first {
            var end = start + 1
            while end < lines.count, header(end) == nil { end += 1 }
            if let i = (start + 1 ..< end).first(where: { key($0) == "hooks" }) {
                if trimmed(i).replacingOccurrences(of: " ", with: "").hasPrefix("hooks=true") { return }
                lines[i] = "hooks = true"
            } else {
                lines.insert("hooks = true", at: start + 1)
            }
        } else if lines.indices.contains(where: { key($0).hasPrefix("features") }) {
            return
        } else {
            if let last = lines.last, last.isEmpty { lines.removeLast() }
            lines += ["", "[features]", "hooks = true", ""]
        }
        if !original.isEmpty { try backup(Data(original.utf8), of: url) }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func patch(_ link: URL, provider: String) throws {
        // Dotfile managers keep settings as links: write the real file, not over the link.
        let url = link.resolvingSymlinksInPath()
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "Nook", code: 1, userInfo: [NSLocalizedDescriptionKey: L("не JSON-объект")])
            }
            root = parsed
            try backup(data, of: url)
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        let suffix = provider == "codex" ? " codex" : ""
        func isOurs(_ command: String) -> Bool {
            command.contains("/Notchy/agent-hook.sh") || command.contains("/Nook/agent-hook.sh")
        }
        let wanted = events(for: provider)
        for event in Set(wanted).union(hooks.keys) {
            var groups = hooks[event] as? [[String: Any]] ?? []
            groups = groups.compactMap { group in
                var group = group
                let inner = (group["hooks"] as? [[String: Any]] ?? []).filter { !isOurs($0["command"] as? String ?? "") }
                if inner.isEmpty { return nil }
                group["hooks"] = inner
                return group
            }
            if wanted.contains(event) {
                var hook: [String: Any] = ["type": "command", "command": "\"\(hookURL.path)\" \(event)\(suffix)"]
                if event == "PermissionRequest" { hook["timeout"] = 130 }
                groups.insert(["hooks": [hook]], at: 0)
            }
            if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        }
        root["hooks"] = hooks
        let out = try JSONSerialization.data(withJSONObject: root,
                                             options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: url, options: [.atomic])
    }
}

extension AgentHub.Session {
    /// Tolerant decoding: fields added later may be missing in an older sessions.json.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = try c.decode(AgentHub.Provider.self, forKey: .provider)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        status = try c.decodeIfPresent(AgentHub.Status.self, forKey: .status) ?? .idle
        tool = try c.decodeIfPresent(String.self, forKey: .tool)
        updated = try c.decodeIfPresent(Date.self, forKey: .updated) ?? Date()
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0
        turnStarted = try c.decodeIfPresent(Date.self, forKey: .turnStarted)
        // Versions before T3 Code saved a finished subagent's report as the person's words.
        prompt = AgentHub.task(from: try c.decodeIfPresent(String.self, forKey: .prompt))
        action = try c.decodeIfPresent(String.self, forKey: .action)
        lastMessage = try c.decodeIfPresent(String.self, forKey: .lastMessage)
        reply = try c.decodeIfPresent(String.self, forKey: .reply)
        took = try c.decodeIfPresent(TimeInterval.self, forKey: .took)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        toolCount = try c.decodeIfPresent(Int.self, forKey: .toolCount) ?? 0
        edited = try c.decodeIfPresent([String].self, forKey: .edited) ?? []
        pendingChecks = try c.decodeIfPresent([String: String].self, forKey: .pendingChecks) ?? [:]
        testsPassed = try c.decodeIfPresent(Bool.self, forKey: .testsPassed)
        committed = try c.decodeIfPresent(Bool.self, forKey: .committed) ?? false
        pushed = try c.decodeIfPresent(Bool.self, forKey: .pushed) ?? false
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        terminal = try c.decodeIfPresent([String: String].self, forKey: .terminal)
    }
}
